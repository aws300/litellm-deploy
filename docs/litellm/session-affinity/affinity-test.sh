#!/usr/bin/env bash
# affinity-test.sh — prove the multi-account session affinity of
# litellm-config.yaml on a given LiteLLM image, locally, without AWS.
#
# Why: the guarantee "one session id -> one Bedrock account unless that account
# is clearly down" rests on LiteLLM router internals (session_affinity pins in
# Redis, cooldown + retry semantics, re-pin on failover) that change between
# releases. This boots the image with the router_settings of litellm-config.yaml
# UNCHANGED, swaps only the Bedrock deployments for three mock accounts
# (mock_account.py), and runs affinity_client.py: stickiness per client family
# across 4 workers, a single 429, a 401, a sustained 500, the per-key group
# (whichever group model_group_affinity_config lists), a sustained 429, and the
# known limits: 403 and connection errors never move a pin. A second LiteLLM
# with enable_weighted_failover flipped runs the sustained-429 check again, to
# show what that setting buys. Exit code 0 = every PASS/FAIL check passed;
# LIMIT / INFO lines are measurements, not failures.
#
# Each check that breaks an account gets its own model group (own deployment
# ids, fail counters, cooldowns and pins) and the mock fails only that group,
# so no check inherits another's cooldown.
#
# Limits of the harness itself: deployments are openai/mock, so Bedrock's own
# exception mapping (ThrottlingException, AccessDenied, STS errors) is not
# exercised, and only non-streaming /v1/chat/completions is sent.
#
# Does NOT touch AWS, the cluster, or any real Redis: everything runs in
# throw-away containers on a private docker network, removed on exit. Files go
# in with `docker cp`, never bind mounts, so it also works when the docker
# daemon runs on another host. Takes ~4 minutes (LiteLLM startup, one
# cooldown_time wait, the 429 retries).
#
#   ./affinity-test.sh                       # ghcr.io/berriai/litellm:v1.113.0
#   ./affinity-test.sh ghcr.io/berriai/litellm:v1.114.0
set -euo pipefail

IMAGE="${1:-ghcr.io/berriai/litellm:v1.113.0}"
HERE="$(cd "$(dirname "$0")" && pwd)"
NET="litellm-affinity-$$"
WORK="$(mktemp -d)"
WORKERS=4

say() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

cleanup() {
  docker rm -f "$NET-redis" "$NET-mock" "$NET-litellm" "$NET-litellm-alt" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

command -v docker >/dev/null || die "docker is required"
python3 -c 'import yaml' 2>/dev/null || die "python3 with PyYAML is required"

say "image $IMAGE"
if ! docker pull -q "$IMAGE" >/dev/null 2>&1; then
  docker image inspect "$IMAGE" >/dev/null 2>&1 || die "cannot pull $IMAGE and it is not present locally"
  say "pull failed; using the local copy of $IMAGE"
fi
docker network create "$NET" >/dev/null

docker run -d --name "$NET-redis" --network "$NET" redis:7-alpine >/dev/null
docker create --name "$NET-mock" --network "$NET" --entrypoint python "$IMAGE" \
  /tmp/mock_account.py acct-a:9001 acct-b:9002 acct-c:9003 >/dev/null
docker cp "$HERE/mock_account.py" "$NET-mock:/tmp/mock_account.py"
docker start "$NET-mock" >/dev/null

# IPv4 addresses, not container names: on a dual-stack docker network the names
# resolve to IPv6 first, which LiteLLM's Redis client may not reach.
ip_of() { docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$1"; }
REDIS_IP="$(ip_of "$NET-redis")"
MOCK_IP="$(ip_of "$NET-mock")"

say "config: router_settings from litellm-config.yaml, deployments -> mock accounts"
python3 - "$HERE/litellm-config.yaml" "$WORK" "$REDIS_IP" "$MOCK_IP" <<'EOF'
import json, sys, yaml
src, work, redis_ip, mock_ip = sys.argv[1:]
cfg = yaml.safe_load(open(src))
ports = {"acct-a": 9001, "acct-b": 9002, "acct-c": 9003}
router = dict(cfg["router_settings"])

# The per-key group is whichever group model_group_affinity_config lists (its
# name changed over time: wb/claude-sonnet-5-5, wb-claude-sonnet-5-5).
main = "claude-sonnet-5-5"
listed = {m["model_name"] for m in cfg["model_list"]}
per_key = [g for g in (router.get("model_group_affinity_config") or {}) if g in listed]
assert len(per_key) == 1, f"expected one per-key group in model_group_affinity_config, found {per_key}"
wb = per_key[0]

def deployments(group, ids):
    return [{"model_name": group,
             "litellm_params": {"model": f"openai/{group}", "api_key": "none",
                                "api_base": f"http://{mock_ip}:{ports[i.rsplit('@', 1)[1]]}/v1"},
             "model_info": {"id": i}} for i in ids]

model_list = []
for group in (main, wb):
    ids = [m["model_info"]["id"] for m in cfg["model_list"] if m["model_name"] == group]
    assert len(ids) == 3, f"{group}: expected 3 deployments in litellm-config.yaml, found {ids}"
    model_list += deployments(group, ids)
# One group per check that breaks an account: own ids -> own counters/cooldowns/pins.
checks = {"single_429": "chk-429-once", "auth_401": "chk-401", "sustained_500": "chk-500",
          "sustained_429": "chk-429-sustained", "forbidden_403": "chk-403", "conn_error": "chk-conn"}
for group in checks.values():
    model_list += deployments(group, [f"{group}@{a}" for a in ports])

router.update(redis_host=redis_ip, redis_port=6379)
router.pop("redis_password", None)
wf = bool(router.get("enable_weighted_failover", False))
general = {"master_key": "sk-affinity-test"}
harness = {"mock_ip": mock_ip, "redis_ip": redis_ip, "ports": ports,
           "cooldown_time": router.get("cooldown_time", 60), "weighted_failover": wf,
           "groups": {"main": main, "wb": wb, **checks}}
yaml.safe_dump({"model_list": model_list, "router_settings": router, "general_settings": general},
               open(f"{work}/config.yaml", "w"))
json.dump(harness, open(f"{work}/harness.json", "w"))

# Variant: enable_weighted_failover flipped, its own group name so its ids and
# pins never meet the main run's in the shared Redis.
alt = "chk-429-sustained-alt"
alt_router = dict(router, enable_weighted_failover=not wf)
yaml.safe_dump({"model_list": deployments(alt, [f"{alt}@{a}" for a in ports]),
                "router_settings": alt_router, "general_settings": general},
               open(f"{work}/config-alt.yaml", "w"))
json.dump(dict(harness, weighted_failover=not wf, groups={"sustained_429": alt}),
          open(f"{work}/harness-alt.json", "w"))

print("router_settings in effect (from litellm-config.yaml; redis_* pointed at the test Redis):")
shown = {k: v for k, v in router.items() if not k.startswith("redis_")}
print("  " + yaml.safe_dump(shown, sort_keys=False, default_flow_style=None).replace("\n", "\n  ").rstrip())
print(f"per-key group: {wb}; variant run: enable_weighted_failover={not wf}")
EOF

# Main: 4 workers, so pins must be shared through Redis, not per process.
# Variant: 1 worker is enough, it only runs the sustained-429 check.
start_litellm() {  # name config workers
  docker create --name "$1" --network "$NET" "$IMAGE" --config /tmp/config.yaml --num_workers "$3" >/dev/null
  docker cp "$WORK/$2" "$1:/tmp/config.yaml"
  docker cp "$HERE/affinity_client.py" "$1:/tmp/affinity_client.py"
  docker start "$1" >/dev/null
}
start_litellm "$NET-litellm" config.yaml "$WORKERS"
start_litellm "$NET-litellm-alt" config-alt.yaml 1
docker cp "$WORK/harness.json" "$NET-litellm:/tmp/harness.json"
docker cp "$WORK/harness-alt.json" "$NET-litellm-alt:/tmp/harness.json"

# Ready = liveliness answers AND every worker logged its startup (liveliness
# alone succeeds as soon as the first worker is up).
wait_litellm() {  # name workers
  local up
  for _ in $(seq 1 120); do
    up="$(docker logs "$1" 2>&1 | grep -c 'Application startup complete' || true)"
    if [ "$up" -ge "$2" ] && docker exec "$1" python -c \
        "import urllib.request; urllib.request.urlopen('http://localhost:4000/health/liveliness', timeout=5)" 2>/dev/null; then
      return 0
    fi
    sleep 3
  done
  docker logs --tail 50 "$1"; die "$1: LiteLLM did not start ($up/$2 workers up)"
}
say "waiting for LiteLLM ($WORKERS workers + variant)"
wait_litellm "$NET-litellm" "$WORKERS"
wait_litellm "$NET-litellm-alt" 1

say "running checks"
rc=0
docker exec "$NET-litellm" python /tmp/affinity_client.py /tmp/harness.json || rc=$?
say "variant: enable_weighted_failover flipped (INFO only)"
docker exec "$NET-litellm-alt" python /tmp/affinity_client.py /tmp/harness.json sustained429 || true
say "pins in Redis (key layout):"
docker exec "$NET-redis" redis-cli --scan --pattern 'deployment_affinity:*' | head -3 || true
exit "$rc"
