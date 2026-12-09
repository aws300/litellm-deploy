#!/usr/bin/env bash
# scale-test.sh — prove LiteLLM scales statelessly with session affinity:
# pods can be added and removed at any time and no session changes account.
#
# Why: LiteLLM always runs as several pods under an HPA, so session affinity
# is only correct if every pin and cooldown counter lives in Redis and no pod
# keeps routing state of its own. This script checks that for one worker mode
# (--num_workers 1 or 4, the two modes of session-affinity.md §5.5):
#
#   1. two instances sharing one Redis, requests round-robin between them
#      (what the Service / Envoy does across pods): 30 sessions, 0 split;
#   2. scale-in: remove instance 1, continue the same sessions on instance 2:
#      0 sessions leave their account;
#   3. scale-out: start a NEW instance 3, continue over instances 2 + 3: 0 moved.
# It also prints each instance's memory after the traffic (docker stats), for
# sizing the two modes.
#
# Same router_settings as litellm-config.yaml (only redis_* are pointed at the
# test Redis); deployments are mock accounts
# (mock_account.py). Does NOT touch AWS, the cluster or any real Redis: all
# containers are throw-away on a private network and removed on exit. Files go
# in with `docker cp`, never bind mounts. Takes ~2-3 minutes.
#
#   ./scale-test.sh            # --num_workers 4
#   ./scale-test.sh 1          # --num_workers 1
#   ./scale-test.sh 4 ghcr.io/berriai/litellm:v1.114.0
set -euo pipefail

WORKERS="${1:-4}"
IMAGE="${2:-ghcr.io/berriai/litellm:v1.113.0}"
HERE="$(cd "$(dirname "$0")" && pwd)"
NET="litellm-scale-$$"
WORK="$(mktemp -d)"
NAMES=()

say() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

cleanup() {
  docker rm -f "${NAMES[@]}" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

[[ $WORKERS == 1 || $WORKERS == 4 ]] || die "worker mode must be 1 or 4"
command -v docker >/dev/null || die "docker is required"
python3 -c 'import yaml' 2>/dev/null || die "python3 with PyYAML is required"
docker pull -q "$IMAGE" >/dev/null 2>&1 || docker image inspect "$IMAGE" >/dev/null 2>&1 \
  || die "cannot pull $IMAGE and it is not present locally"
docker network create "$NET" >/dev/null

ip_of() { docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$1"; }

NAMES+=("$NET-redis"); docker run -d --name "$NET-redis" --network "$NET" redis:7-alpine >/dev/null
NAMES+=("$NET-mock")
docker create --name "$NET-mock" --network "$NET" --entrypoint python "$IMAGE" \
  /tmp/mock_account.py acct-a:9001 acct-b:9002 acct-c:9003 >/dev/null
docker cp "$HERE/mock_account.py" "$NET-mock:/tmp/mock_account.py"
docker cp "$HERE/scale_client.py" "$NET-mock:/tmp/scale_client.py"
docker start "$NET-mock" >/dev/null
REDIS_IP="$(ip_of "$NET-redis")"
MOCK_IP="$(ip_of "$NET-mock")"

# The config: litellm-config.yaml's router_settings with redis_* -> test Redis.
python3 - "$HERE/litellm-config.yaml" "$WORK" "$REDIS_IP" "$MOCK_IP" <<'EOF'
import sys, yaml
src, work, redis_ip, mock_ip = sys.argv[1:]
cfg = yaml.safe_load(open(src))
ports = {"acct-a": 9001, "acct-b": 9002, "acct-c": 9003}
ids = [m["model_info"]["id"] for m in cfg["model_list"] if m["model_name"] == "claude-sonnet-5-5"]
model_list = [{"model_name": "claude-sonnet-5-5",
               "litellm_params": {"model": "openai/mock", "api_key": "none",
                                  "api_base": f"http://{mock_ip}:{ports[i.rsplit('@', 1)[1]]}/v1"},
               "model_info": {"id": i}} for i in ids]
base = {"model_list": model_list, "general_settings": {"master_key": "sk-scale-test"}}
router = {k: v for k, v in cfg["router_settings"].items() if not k.startswith("redis_")}
yaml.safe_dump({**base, "router_settings": {**router, "redis_host": redis_ip, "redis_port": 6379}},
               open(f"{work}/config.yaml", "w"))
EOF

# start_instance <name>: create, copy the config in, start (no wait).
start_instance() {
  NAMES+=("$NET-$1")
  docker create --name "$NET-$1" --network "$NET" "$IMAGE" \
    --config /tmp/config.yaml --num_workers "$WORKERS" >/dev/null
  docker cp "$WORK/config.yaml" "$NET-$1:/tmp/config.yaml"
  docker start "$NET-$1" >/dev/null
}
# wait_ready <name>...: every worker logged startup and liveliness answers.
wait_ready() {
  local n
  for n in "$@"; do
    for _ in $(seq 1 150); do
      if [[ $(docker logs "$NET-$n" 2>&1 | grep -c 'Application startup complete') -ge $WORKERS ]] \
        && docker exec "$NET-$n" python -c \
          "import urllib.request; urllib.request.urlopen('http://localhost:4000/health/liveliness')" 2>/dev/null; then
        continue 2
      fi
      sleep 2
    done
    docker logs --tail 40 "$NET-$n"; die "$n did not start"
  done
}
client() { docker exec "$NET-mock" python /tmp/scale_client.py "$@"; }
mem() {
  local n
  for n in "$@"; do
    printf '    %s: %s\n' "$n" "$(docker stats --no-stream --format '{{.MemUsage}}' "$NET-$n")"
  done
}

say "mode: --num_workers $WORKERS, image $IMAGE"
start_instance p1; start_instance p2
wait_ready p1 p2
P1="$(ip_of "$NET-p1")"; P2="$(ip_of "$NET-p2")"
status=0

say "1. two instances, shared Redis, round robin"
client start /tmp/state.json "$P1" "$P2" && echo "[PASS] no session split across instances" \
  || { echo "[FAIL] sessions split across instances"; status=1; }

say "2. scale-in: remove instance 1, continue on instance 2"
docker rm -f "$NET-p1" >/dev/null
client resume /tmp/state.json "$P2" && echo "[PASS] scale-in kept every session on its account" \
  || { echo "[FAIL] scale-in moved sessions"; status=1; }

say "3. scale-out: start a new instance 3, continue over instances 2 + 3"
start_instance p3; wait_ready p3
P3="$(ip_of "$NET-p3")"
client resume /tmp/state.json "$P2" "$P3" && echo "[PASS] scale-out kept every session on its account" \
  || { echo "[FAIL] scale-out moved sessions"; status=1; }

say "memory after traffic (--num_workers $WORKERS)"
mem p2 p3
exit "$status"
