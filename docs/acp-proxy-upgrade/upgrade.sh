#!/usr/bin/env bash
# shellcheck disable=SC2016  # the sh -c '...' bodies run inside the pods: $1 expands there
# Upgrade the acp-proxy that acp-proxy/CloudNativeFormation.yaml installed
# to ghcr.io/heisnash/acp-proxy:<version> (chart oci://ghcr.io/heisnash/charts/acp-proxy)
# and change its replica count (default: 0.3.0, 6 replicas). The steps and why they are
# in this order are explained in ../acp-proxy-upgrade-0.3.0.md.
#
# The upgrade goes through CloudFormation, never a direct `helm upgrade`: the
# Custom::AcpProxyDeploy Lambda re-runs `helm upgrade --install` on every stack update
# with values it regenerates (secrets, endpoints, hostnames), so a manual helm change
# would be overwritten by the next stack update. The script creates a change set with
# --use-previous-template, changes only the five AcpProxy* image/chart/replica
# parameters (all others keep their previous values), and refuses to execute if
# the change set touches any resource other than AcpProxyDeploy.
#
# Why login migration: account ownership is rendezvous-hashed (HRW) over the live
# pods. Going from N to M pods moves about (M-N)/M of the accounts to the NEW pods,
# whose EBS volumes start empty. A custom account (device-flow login, the only kind
# this template sets up) cannot log in headlessly, so on its new pod it would show
# "needs re-login" and wait for a human. The script copies each moved account's kiro
# HOME (its login) from the old owner's volume to the new owner's volume and runs the
# account check, so the login carries over. Accounts with autoLogin (managed Identity
# Center) are not copied: they sign themselves in on the new pod.
#
# Modes:
#   --plan            read-only preview + a change set that is created, shown, deleted
#   (default)         snapshot, change set, confirm, execute, wait for the rollout,
#                     migrate logins, check every account
#   --migrate-only D  skip the stack update; redo the migration + checks from D/before.json
#                     (when an earlier run was interrupted after the stack update)
#
# Run it in AWS CloudShell (or anywhere with aws, kubectl, jq, python3, curl) with
# kubectl already pointed at the stack's EKS cluster (`aws eks update-kubeconfig`).
# It takes 10-20 minutes; run it inside tmux so a dropped session does not stop it:
#
#   tmux new -s acp-upgrade
#   ./upgrade.sh --stack <stack> --region <region> --plan
#   ./upgrade.sh --stack <stack> --region <region>
#
# The working directory (default ./acp-proxy-upgrade-<stack>-<UTC timestamp>) keeps
# before.json, the change set, the per-account migration log and result.tsv. It holds
# account ids/usernames but no secrets; the admin token lives in a temp file that is
# removed on exit.
set -euo pipefail

# Fixed by the template (ReleaseName/Namespace acp-proxy) and the chart (headless
# Service acp-proxy-headless, port 8080). They form the HRW member names
# acp-proxy-N.acp-proxy-headless.acp-proxy.svc.cluster.local:8080; the script checks
# its prediction against the owners the running pods report before relying on it.
NS=acp-proxy
STS=acp-proxy
HEADLESS=acp-proxy-headless
PORT=8080
TEMPLATE_PARAMS=(AcpProxyChartRef AcpProxyChartVersion AcpProxyImageRepository AcpProxyImageTag AcpProxyReplicas AcpProxyPersistence DeployAcpProxy)

STACK=""
REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"
REPLICAS=6
VERSION=0.3.0
CHART_REF=oci://ghcr.io/heisnash/charts/acp-proxy
IMAGE_REPO=ghcr.io/heisnash/acp-proxy
MODE=apply
ASSUME_YES=0
MIGRATE=1
ALLOW_OTHER_CHANGES=0
WORKDIR=""

usage() {
  cat <<EOF
Usage: $0 --stack NAME [--region REGION] [options]

  --stack NAME            CloudFormation stack created from CloudNativeFormation.yaml
  --region REGION         stack region (default: \$AWS_REGION / \$AWS_DEFAULT_REGION)
  --replicas N            target acp-proxy pods, 1-10 (default: $REPLICAS)
  --version X.Y.Z         chart version = image tag (default: $VERSION)
  --chart-ref REF         default: $CHART_REF
  --image-repo REPO       default: $IMAGE_REPO
  --plan                  preview only: nothing is changed
  --yes                   do not ask for confirmation
  --no-migrate            do not copy logins to the accounts' new pods
  --migrate-only DIR      skip the stack update; migrate + check using DIR/before.json
  --allow-other-changes   execute even if the change set touches more than AcpProxyDeploy
  --workdir DIR           where to keep snapshots and logs
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --stack) STACK="$2"; shift 2 ;;
    --region) REGION="$2"; shift 2 ;;
    --replicas) REPLICAS="$2"; shift 2 ;;
    --version) VERSION="$2"; shift 2 ;;
    --chart-ref) CHART_REF="$2"; shift 2 ;;
    --image-repo) IMAGE_REPO="$2"; shift 2 ;;
    --plan) MODE=plan; shift ;;
    --yes) ASSUME_YES=1; shift ;;
    --no-migrate) MIGRATE=0; shift ;;
    --migrate-only) MODE=migrate; WORKDIR="$2"; shift 2 ;;
    --allow-other-changes) ALLOW_OTHER_CHANGES=1; shift ;;
    --workdir) WORKDIR="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

log()  { printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
warn() { printf '[%s] WARNING: %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "$1 is required (not on PATH)"; }
cfn()  { aws cloudformation --region "$REGION" "$@"; }
k()    { kubectl -n "$NS" "$@"; }

confirm() { # returns 1 when declined
  [[ $ASSUME_YES == 1 ]] && return 0
  [[ -t 0 ]] || return 1
  local a; read -r -p "$1 [y/N] " a
  [[ $a == y || $a == Y || $a == yes ]]
}

# ---------------------------------------------------------------------------
# HRW ownership, a line-for-line port of backend/internal/cluster/cluster.go
# (ownerOf/weight/hash64/mix64). Prints {"<account id>": "acp-proxy-K", ...} for
# the given replica count.
# ---------------------------------------------------------------------------
HRW_PY=$(cat <<'PY'
import json, sys
M = (1 << 64) - 1
def fnv64a(s):
    h = 0xcbf29ce484222325
    for b in s.encode():
        h ^= b
        h = (h * 0x100000001b3) & M
    return h
def mix64(x):
    x ^= x >> 30; x = (x * 0xbf58476d1ce4e5b9) & M
    x ^= x >> 27; x = (x * 0x94d049bb133111eb) & M
    x ^= x >> 31
    return x
def owner(members, key):
    if len(members) == 1:
        return members[0]
    best, bh = "", 0
    kh = (fnv64a(key) * 0x9E3779B97F4A7C15) & M
    for m in members:
        h = mix64(kh ^ fnv64a(m))
        if best == "" or h > bh or (h == bh and m < best):
            best, bh = m, h
    return best
n, path, sts, headless, ns, port = sys.argv[1:7]
members = [f"{sts}-{i}.{headless}.{ns}.svc.cluster.local:{port}" for i in range(int(n))]
accts = json.load(open(path))
print(json.dumps({a["id"]: owner(members, "acct\x00" + a["id"]).split(".")[0] for a in accts}))
PY
)
predict() { python3 -I -c "$HRW_PY" "$1" "$2" "$STS" "$HEADLESS" "$NS" "$PORT"; }

# ---------------------------------------------------------------------------
# Admin API through a port-forward to pod 0 (the image has no curl; the accounts
# list fans out to every pod, and account actions are forwarded to the owner).
# ---------------------------------------------------------------------------
PF_PID=""
ADMIN=""
AUTH_FILE=""
pf_stop() {
  if [[ -n $PF_PID ]]; then kill "$PF_PID" 2>/dev/null || true; wait "$PF_PID" 2>/dev/null || true; fi
  PF_PID=""
}
cleanup() { pf_stop; [[ -n $AUTH_FILE ]] && rm -f "$AUTH_FILE"; return 0; }
trap cleanup EXIT

pf_start() {
  pf_stop
  local port=$((20000 + RANDOM % 20000)) i
  # kubectl itself in the background (not via the k() function): $! must be the
  # kubectl process, or killing it would leave the port-forward running.
  kubectl -n "$NS" port-forward "pod/${STS}-0" "${port}:${PORT}" >"$WORKDIR/port-forward.log" 2>&1 &
  PF_PID=$!
  ADMIN="http://127.0.0.1:${port}"
  for i in $(seq 1 30); do
    curl -fsS -o /dev/null --max-time 3 "$ADMIN/healthz" 2>/dev/null && return 0
    kill -0 "$PF_PID" 2>/dev/null || break
    sleep 1
  done
  die "port-forward to ${STS}-0 failed: $(tail -3 "$WORKDIR/port-forward.log" 2>/dev/null)"
}

load_admin_token() {
  AUTH_FILE=$(mktemp)
  chmod 600 "$AUTH_FILE"
  local tok
  tok=$(k get secret acp-proxy -o jsonpath='{.data.ACP_ADMIN_TOKEN}' | base64 -d)
  [[ -n $tok ]] || die "secret acp-proxy has no ACP_ADMIN_TOKEN"
  printf 'Authorization: Bearer %s\n' "$tok" >"$AUTH_FILE"
}

admin() { curl -fsS -X "$1" -H @"$AUTH_FILE" --max-time "${3:-60}" "$ADMIN$2"; }

snapshot() {
  admin GET /admin/api/accounts 120 | jq '[.accounts[] | {id, username, replica: (.replica // ""),
    loggedIn: (.loggedIn // false), needsRelogin: (.needsRelogin // false),
    autoLogin: (.autoLogin // false), custom: (.custom // false),
    disabled: (.disabled // false), source: (.source // "")}]'
}

# Every account's reported owner must equal the HRW prediction for n pods (a single
# pod reports "" — not multi-replica — which means pod 0).
owners_match() {
  local snap=$1 n=$2 pred
  pred=$(predict "$n" "$snap")
  jq -e --argjson p "$pred" --arg p0 "${STS}-0" \
    'all(.[]; (if .replica == "" then $p0 else .replica end) == $p[.id])' "$snap" >/dev/null
}

distribution() { # snapshot predicted-json -> "acp-proxy-0=12 acp-proxy-1=9 ..."
  jq -r --argjson p "$2" '[.[] | select(.disabled | not) | $p[.id]] | group_by(.) | map("\(.[0])=\(length)") | join("  ")' "$1"
}

# ---------------------------------------------------------------------------
# Copy one account's kiro HOME from its old owner pod to its new owner pod.
# Skipped: tmp/.run/work (transient) and .kiro/agents (the agent file the new owner
# writes itself; an existing one there is kept). The swap is atomic per account.
# Returns 2 when the old pod has no HOME for the account.
# ---------------------------------------------------------------------------
copy_home() {
  local id=$1 src=$2 dst=$3 d="/data/accounts/$1" has
  has=$(k exec "$src" -c acp-proxy -- sh -c '[ -d "$1/home" ] && echo yes || echo no' sh "$d") || return 1
  [[ $has == yes ]] || return 2
  k exec "$src" -c acp-proxy -- tar -C "$d" -cf - --anchored \
      --exclude=home/tmp --exclude=home/.run --exclude=home/work --exclude=home/.kiro/agents home \
    | k exec -i "$dst" -c acp-proxy -- sh -c '
        set -e
        d="$1"; s="$d/.migrate"
        mkdir -p "$d"; rm -rf "$s"; mkdir -m 700 "$s"
        tar -C "$s" -xpf -
        if [ -d "$d/home/.kiro/agents" ]; then
          mkdir -p "$s/home/.kiro"; cp -a "$d/home/.kiro/agents" "$s/home/.kiro/"
        fi
        rm -rf "$d/home"; mv "$s/home" "$d/home"; rmdir "$s"
        mkdir -p -m 700 "$d/home/tmp" "$d/home/.run" "$d/home/work"' sh "$d"
}

# After a successful copy, set the old pod's copy aside (kept as a backup) so two
# pods never hold live credentials for one account: if the new owner is briefly
# down and ownership falls back to the old pod, it finds no login instead of
# refreshing a stale token.
retire_old_home() {
  local d="/data/accounts/$1"
  k exec "$2" -c acp-proxy -- sh -c \
    '[ ! -d "$1/home" ] || mv "$1/home" "$1/home.migrated-$(date -u +%Y%m%dT%H%M%SZ)"' sh "$d"
}

check_account() { # id -> "true"/"false" (loggedIn after a fresh whoami on the owner)
  admin POST "/admin/api/accounts/$1/check" 300 | jq -r '.loggedIn // false' 2>/dev/null || echo false
}

# ===========================================================================
# 0. Preflight
# ===========================================================================
for c in aws kubectl jq python3 curl base64; do need "$c"; done
[[ -n $STACK ]] || { usage >&2; die "--stack is required"; }
[[ -n $REGION ]] || die "--region is required (or set AWS_REGION)"
if ! [[ $REPLICAS =~ ^[0-9]+$ ]] || (( REPLICAS < 1 || REPLICAS > 10 )); then die "--replicas must be 1-10 (template MaxValue)"; fi
[[ $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "--version must be X.Y.Z"
# Decide this before anything is created: a prompt that cannot be answered would
# otherwise leave an unexecuted change set on the stack.
if [[ $MODE == apply && $ASSUME_YES != 1 && ! -t 0 ]]; then die "stdin is not a terminal: add --yes to run without the confirmation prompt"; fi

if [[ $MODE == migrate ]]; then
  [[ -f $WORKDIR/before.json ]] || die "$WORKDIR/before.json not found"
  if [[ -f $WORKDIR/target.json ]]; then # the target of the run that wrote before.json
    REPLICAS=$(jq -r .replicas "$WORKDIR/target.json")
    VERSION=$(jq -r .version "$WORKDIR/target.json")
    IMAGE_REPO=$(jq -r .imageRepo "$WORKDIR/target.json")
  fi
else
  WORKDIR=${WORKDIR:-./acp-proxy-upgrade-${STACK}-$(date -u +%Y%m%dT%H%M%SZ)}
  mkdir -p "$WORKDIR"
fi
log "working directory: $WORKDIR"

log "reading stack $STACK ($REGION)"
STACK_JSON=$(cfn describe-stacks --stack-name "$STACK" --query 'Stacks[0]' --output json) || die "cannot describe stack $STACK"
param()  { jq -r --arg k "$1" '(.Parameters // [])[] | select(.ParameterKey == $k) | .ParameterValue' <<<"$STACK_JSON"; }
output() { jq -r --arg k "$1" '(.Outputs // [])[] | select(.OutputKey == $k) | .OutputValue' <<<"$STACK_JSON"; }

STATUS=$(jq -r .StackStatus <<<"$STACK_JSON")
case $STATUS in
  CREATE_COMPLETE|UPDATE_COMPLETE|UPDATE_ROLLBACK_COMPLETE) ;;
  *) [[ $MODE == migrate ]] || die "stack is $STATUS; it must be CREATE_COMPLETE, UPDATE_COMPLETE or UPDATE_ROLLBACK_COMPLETE" ;;
esac
for p in "${TEMPLATE_PARAMS[@]}"; do
  jq -e --arg k "$p" 'any((.Parameters // [])[]; .ParameterKey == $k)' <<<"$STACK_JSON" >/dev/null \
    || die "stack has no parameter $p: it was not created from acp-proxy/CloudNativeFormation.yaml (or from a version without it)"
done
[[ $(param DeployAcpProxy) == true ]] || die "DeployAcpProxy is not true on this stack"
PERSIST=$(param AcpProxyPersistence)
CLUSTER=$(output EksClusterName)
[[ -n $CLUSTER ]] || die "stack output EksClusterName is missing"

log "checking that kubectl points at $CLUSTER"
WANT_EP=$(aws eks describe-cluster --region "$REGION" --name "$CLUSTER" --query cluster.endpoint --output text)
HAVE_EP=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)
[[ ${HAVE_EP%/} == "${WANT_EP%/}" ]] || die "kubectl targets '${HAVE_EP:-<none>}', not $CLUSTER ($WANT_EP). Run: aws eks update-kubeconfig --region $REGION --name $CLUSTER"

STS_JSON=$(k get sts "$STS" -o json) || die "statefulset $NS/$STS not found"
CUR_REPLICAS=$(jq -r '.spec.replicas' <<<"$STS_JSON")
CUR_READY=$(jq -r '.status.readyReplicas // 0' <<<"$STS_JSON")
CUR_IMAGE=$(jq -r '.spec.template.spec.containers[0].image' <<<"$STS_JSON")

TARGET_IMAGE="$IMAGE_REPO:$VERSION"
cat >&2 <<EOF

  stack                $STACK ($STATUS)
  cluster              $CLUSTER
  persistence          $PERSIST
                       now                                   -> target
  chart                $(param AcpProxyChartRef) $(param AcpProxyChartVersion)
                       -> $CHART_REF $VERSION
  image                $CUR_IMAGE
                       -> $TARGET_IMAGE
  replicas             $CUR_REPLICAS (ready $CUR_READY) -> $REPLICAS

EOF

if [[ $MODE != migrate ]]; then
  # The chart and image must be anonymously pullable (the Lambda pulls the chart
  # without credentials; the nodes pull the image without an imagePullSecret).
  ghcr_has() { # repo-path tag
    local tok
    tok=$(curl -fsS "https://ghcr.io/token?scope=repository:$1:pull" | jq -r .token) || return 1
    curl -fsS -o /dev/null -H "Authorization: Bearer $tok" \
      -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json' \
      "https://ghcr.io/v2/$1/manifests/$2"
  }
  if [[ $CHART_REF == oci://ghcr.io/* ]]; then
    ghcr_has "${CHART_REF#oci://ghcr.io/}" "$VERSION" || die "chart $CHART_REF:$VERSION is not publicly pullable"
  fi
  if [[ $IMAGE_REPO == ghcr.io/* ]]; then
    ghcr_has "${IMAGE_REPO#ghcr.io/}" "$VERSION" || die "image $TARGET_IMAGE is not publicly pullable"
  fi
  log "chart and image are publicly pullable"
  [[ $CUR_READY == "$CUR_REPLICAS" ]] || die "only $CUR_READY of $CUR_REPLICAS pods are ready; fix that before upgrading (ownership would not match)"
  if (( REPLICAS < CUR_REPLICAS )) && [[ $MIGRATE == 1 ]]; then
    die "scaling down ($CUR_REPLICAS -> $REPLICAS): the removed pods are gone before their logins could be copied. Re-run with --no-migrate (their accounts then need a re-login in the console)"
  fi
fi

if [[ $PERSIST != true ]]; then
  warn "AcpProxyPersistence=$PERSIST: /data is an emptyDir. Every restarted pod loses its logins,"
  warn "so after this upgrade EVERY custom account needs a human re-login in the console."
  warn "There is nothing to migrate; login migration is disabled."
  MIGRATE=0
fi

load_admin_token
pf_start

# ===========================================================================
# 1. Snapshot + ownership preview
# ===========================================================================
if [[ $MODE != migrate ]]; then
  snapshot >"$WORKDIR/before.json"
  owners_match "$WORKDIR/before.json" "$CUR_REPLICAS" \
    || die "the owners the pods report do not match HRW over $CUR_REPLICAS pods (membership not settled, or pod identity differs); not safe to predict the migration"
fi
BEFORE="$WORKDIR/before.json"
if [[ $MODE == migrate ]]; then # owners as recorded before the upgrade
  PRED_NOW=$(jq --arg p0 "${STS}-0" 'map({(.id): (if .replica == "" then $p0 else .replica end)}) | add // {}' "$BEFORE")
else
  PRED_NOW=$(predict "$CUR_REPLICAS" "$BEFORE")
  jq -n --argjson r "$REPLICAS" --arg v "$VERSION" --arg i "$IMAGE_REPO" --arg c "$CHART_REF" \
    '{replicas: $r, version: $v, imageRepo: $i, chartRef: $c}' >"$WORKDIR/target.json"
fi
PRED_NEW=$(predict "$REPLICAS" "$BEFORE")
echo "$PRED_NEW" >"$WORKDIR/owners-target.json"

# Accounts to copy: enabled, not auto-login, owner changes.
jq --argjson now "$PRED_NOW" --argjson new "$PRED_NEW" \
  '[.[] | select((.disabled | not) and (.autoLogin | not) and $now[.id] != $new[.id])
        | {id, username, loggedIn, from: $now[.id], to: $new[.id]}]' "$BEFORE" >"$WORKDIR/moves.json"

TOTAL=$(jq '[.[] | select(.disabled | not)] | length' "$BEFORE")
LOGGED=$(jq '[.[] | select((.disabled | not) and .loggedIn)] | length' "$BEFORE")
MOVES=$(jq 'length' "$WORKDIR/moves.json")
AUTO_MOVES=$(jq --argjson now "$PRED_NOW" --argjson new "$PRED_NEW" \
  '[.[] | select((.disabled | not) and .autoLogin and $now[.id] != $new[.id])] | length' "$BEFORE")
cat >&2 <<EOF
  enabled accounts     $TOTAL (logged in now: $LOGGED)
  owners now           $(distribution "$BEFORE" "$PRED_NOW")
  owners after         $(distribution "$BEFORE" "$PRED_NEW")
  moving to a new pod  $MOVES device-flow/UI accounts (login copied: $([[ $MIGRATE == 1 ]] && echo yes || echo NO)), $AUTO_MOVES auto-login accounts (sign in by themselves)

EOF
if (( MOVES > 0 )); then
  jq -r '.[] | "    \(.username)  \(.from) -> \(.to)\(if .loggedIn then "" else "  (not logged in now)" end)"' "$WORKDIR/moves.json" >&2
  echo >&2
fi

# ===========================================================================
# 2. Change set (plan: create, show, delete; apply: create, show, confirm, execute)
# ===========================================================================
if [[ $MODE != migrate ]]; then
  CS="acp-proxy-${VERSION//./-}-r${REPLICAS}-$(date -u +%Y%m%d%H%M%S)"
  PARAMS=$(jq -c --arg ref "$CHART_REF" --arg ver "$VERSION" --arg img "$IMAGE_REPO" --arg reps "$REPLICAS" '
    [(.Parameters // [])[].ParameterKey] | map(
      if   . == "AcpProxyChartRef"        then {ParameterKey: ., ParameterValue: $ref}
      elif . == "AcpProxyChartVersion"    then {ParameterKey: ., ParameterValue: $ver}
      elif . == "AcpProxyImageRepository" then {ParameterKey: ., ParameterValue: $img}
      elif . == "AcpProxyImageTag"        then {ParameterKey: ., ParameterValue: $ver}
      elif . == "AcpProxyReplicas"        then {ParameterKey: ., ParameterValue: $reps}
      else {ParameterKey: ., UsePreviousValue: true} end)' <<<"$STACK_JSON")
  log "creating change set $CS (previous template, 5 AcpProxy* parameters changed)"
  cfn create-change-set --stack-name "$STACK" --change-set-name "$CS" --change-set-type UPDATE \
    --use-previous-template --parameters "$PARAMS" \
    --capabilities CAPABILITY_IAM CAPABILITY_NAMED_IAM >/dev/null
  NOCHANGE=0
  if ! cfn wait change-set-create-complete --stack-name "$STACK" --change-set-name "$CS" 2>/dev/null; then
    REASON=$(cfn describe-change-set --stack-name "$STACK" --change-set-name "$CS" --query StatusReason --output text)
    if [[ $REASON == *"didn't contain changes"* || $REASON == *"No updates"* ]]; then
      NOCHANGE=1
    else
      die "change set failed: $REASON"
    fi
  fi
  cfn describe-change-set --stack-name "$STACK" --change-set-name "$CS" --output json >"$WORKDIR/changeset.json"
  if [[ $NOCHANGE == 1 ]]; then
    log "the stack already has these parameters (no changes)"
    cfn delete-change-set --stack-name "$STACK" --change-set-name "$CS"
  else
    log "change set resources:"
    jq -r '.Changes[].ResourceChange | "    \(.Action)  \(.LogicalResourceId)  \(.ResourceType)  replacement=\(.Replacement // "-")"' "$WORKDIR/changeset.json" >&2
    OTHER=$(jq '[.Changes[].ResourceChange | select(.LogicalResourceId != "AcpProxyDeploy")] | length' "$WORKDIR/changeset.json")
    if [[ $MODE == plan ]]; then
      cfn delete-change-set --stack-name "$STACK" --change-set-name "$CS"
      (( OTHER == 0 )) || warn "the change set touches $OTHER resource(s) besides AcpProxyDeploy; apply would refuse without --allow-other-changes"
      log "plan only: change set deleted, nothing changed. Snapshot and preview are in $WORKDIR"
      exit 0
    fi
    if (( OTHER > 0 )) && [[ $ALLOW_OTHER_CHANGES != 1 ]]; then
      cfn delete-change-set --stack-name "$STACK" --change-set-name "$CS"
      die "the change set touches $OTHER resource(s) besides AcpProxyDeploy (see above); review, then re-run with --allow-other-changes"
    fi
    if ! confirm "Execute change set $CS on $STACK (rolling restart of all acp-proxy pods)?"; then
      cfn delete-change-set --stack-name "$STACK" --change-set-name "$CS"
      die "aborted; change set deleted, nothing changed"
    fi
    pf_stop   # pod 0 restarts during the rollout
    log "executing change set; the Lambda runs helm upgrade (a few minutes)"
    cfn execute-change-set --stack-name "$STACK" --change-set-name "$CS"
    if ! cfn wait stack-update-complete --stack-name "$STACK"; then
      cfn describe-stack-events --stack-name "$STACK" --max-items 20 \
        --query 'StackEvents[?contains(ResourceStatus, `FAILED`)].[Timestamp,LogicalResourceId,ResourceStatusReason]' --output text >&2 || true
      die "stack update did not complete (CloudFormation rolls the parameters back; pods return to the previous chart/replicas)"
    fi
    log "stack update complete"
  fi
  if [[ $MODE == plan ]]; then log "plan only: nothing changed"; exit 0; fi
fi

# ===========================================================================
# 3. Rollout. The Lambda only waits for ONE ready pod, so the stack completes
#    before the StatefulSet has finished rolling; wait for all of it here.
# ===========================================================================
log "waiting for statefulset rollout ($REPLICAS pods, image $TARGET_IMAGE)"
k rollout status "sts/$STS" --timeout=20m
STS_JSON=$(k get sts "$STS" -o json)
jq -e --argjson n "$REPLICAS" '.spec.replicas == $n and (.status.readyReplicas // 0) == $n and
  (.status.updatedReplicas // 0) == $n and .status.currentRevision == .status.updateRevision' <<<"$STS_JSON" >/dev/null \
  || die "statefulset is not fully rolled out: $(jq -c '{spec: .spec.replicas, ready: .status.readyReplicas, updated: .status.updatedReplicas}' <<<"$STS_JSON")"
BAD=$(k get pods -l app=acp-proxy -o json | jq -r --arg img "$TARGET_IMAGE" '.items[] | select(.spec.containers[0].image != $img) | .metadata.name')
[[ -z $BAD ]] || die "pods not on $TARGET_IMAGE: $BAD"
log "all $REPLICAS pods ready on $TARGET_IMAGE"

pf_start

# Wait until every pod has joined the membership: the owners pod 0 reports must
# equal the HRW prediction for the new pod count.
log "waiting for cluster membership to settle"
for i in $(seq 1 36); do
  snapshot >"$WORKDIR/after-rollout.json"
  owners_match "$WORKDIR/after-rollout.json" "$REPLICAS" && break
  (( i == 36 )) && die "owners still differ from HRW over $REPLICAS pods after 6 minutes (see $WORKDIR/after-rollout.json)"
  sleep 10
done
sleep 15   # past the 8s handoff grace: old owners have closed the moved accounts' processes
log "membership settled"

# ===========================================================================
# 4. Migrate logins of moved accounts
# ===========================================================================
: >"$WORKDIR/migrate.log"
declare -A MIGRATED=()
if [[ $MIGRATE == 1 ]] && (( MOVES > 0 )); then
  log "copying $MOVES login(s) to their new pods"
  while IFS=$'\t' read -r id user from to; do
    [[ $id =~ ^[a-z0-9][a-z0-9-]*$ ]] || { warn "skipping unexpected account id '$id'"; continue; }
    # Already logged in on the new pod (a re-run, or a human signed it in): never
    # overwrite that newer login with the old copy.
    if [[ $(check_account "$id") == true ]]; then
      MIGRATED[$id]="already"
      retire_old_home "$id" "$from" 2>>"$WORKDIR/migrate.log" || true
      log "  $user: already logged in on $to"
      printf '%s\t%s\t%s\t%s\talready\ttrue\n' "$id" "$user" "$from" "$to" >>"$WORKDIR/migrate.log"
      continue
    fi
    if copy_home "$id" "$from" "$to" 2>>"$WORKDIR/migrate.log"; then
      ok=$(check_account "$id")
      MIGRATED[$id]="copied"
      if [[ $ok == true ]]; then retire_old_home "$id" "$from" 2>>"$WORKDIR/migrate.log" || warn "  $user: could not set the old copy aside on $from"; fi
      log "  $user: $from -> $to copied, logged in: $ok"
      printf '%s\t%s\t%s\t%s\tcopied\t%s\n' "$id" "$user" "$from" "$to" "$ok" >>"$WORKDIR/migrate.log"
    else
      rc=$?
      MIGRATED[$id]=$([[ $rc == 2 ]] && echo "no-home" || echo "copy-failed")
      warn "  $user: $from -> $to ${MIGRATED[$id]} (see $WORKDIR/migrate.log)"
      printf '%s\t%s\t%s\t%s\t%s\tfalse\n' "$id" "$user" "$from" "$to" "${MIGRATED[$id]}" >>"$WORKDIR/migrate.log"
    fi
  done < <(jq -r '.[] | [.id, .username, .from, .to] | @tsv' "$WORKDIR/moves.json")
fi

# ===========================================================================
# 5. Check every enabled account (a restarted pod only knows an account's state
#    after a whoami) and report.
# ===========================================================================
log "checking every enabled account on its owner"
printf 'username\tid\towner\tbefore\tmigration\tlogged_in_now\n' >"$WORKDIR/result.tsv"
FAILED=0
AUTO_FAILED=0
while IFS=$'\t' read -r id user was auto; do
  owner=$(jq -r --arg id "$id" '.[$id]' <<<"$PRED_NEW")
  now=$(check_account "$id")   # for an auto-login account this also signs it in if needed
  mig=${MIGRATED[$id]:-$([[ $auto == true ]] && echo "auto-login" || echo "-")}
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$user" "$id" "$owner" "$was" "$mig" "$now" >>"$WORKDIR/result.tsv"
  if [[ $was == true && $now != true ]]; then
    if [[ $auto == true ]]; then AUTO_FAILED=$((AUTO_FAILED + 1)); else FAILED=$((FAILED + 1)); fi
  fi
done < <(jq -r '.[] | select(.disabled | not) | [.id, .username, (.loggedIn | tostring), (.autoLogin | tostring)] | @tsv' "$BEFORE")
snapshot >"$WORKDIR/after.json"

column -t -s $'\t' "$WORKDIR/result.tsv" >&2 2>/dev/null || cat "$WORKDIR/result.tsv" >&2
echo >&2
NOW_LOGGED=$(awk -F'\t' 'NR > 1 && $6 == "true"' "$WORKDIR/result.tsv" | wc -l | tr -d ' ')
log "logged in: $NOW_LOGGED of $TOTAL enabled accounts (before: $LOGGED)"
if (( AUTO_FAILED > 0 )); then
  warn "$AUTO_FAILED auto-login account(s) are not signed in yet: they log in headlessly on their own; see the console (Check) in a few minutes"
fi
if (( FAILED > 0 )); then
  warn "$FAILED device-flow account(s) were logged in before and are not now: console -> Accounts -> Login for each (rows with logged_in_now=false above)"
  exit 1
fi
log "done. Logs and snapshots: $WORKDIR"
