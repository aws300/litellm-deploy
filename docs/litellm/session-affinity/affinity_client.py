"""Checks run by affinity-test.sh inside the LiteLLM container (stdlib only).

    python affinity_client.py <harness.json> [check ...]

harness.json (written by affinity-test.sh) names the mock host, the Redis IP,
the model groups and the router_settings in effect. With no check names every
check runs; otherwise only the named ones (see CHECKS at the bottom).

Each check prints the account that served every turn and one verdict:
  PASS / FAIL  a guarantee the doc promises; FAIL = regression, exit code 1
  LIMIT        a known limitation of LiteLLM v1.113.0, measured and reported
  INFO         a measurement without a promise (e.g. a variant config)

Isolation: every check that breaks an account uses its own model group (own
deployment ids, so own fail counters, cooldowns and pins), and the mock fails
only that group's upstream model. Checks do not leak cooldowns into each other
and need no Redis flush or restart in between.

Clients are identified the way the real ones do it (LiteLLM v1.113.0,
litellm/proxy/litellm_pre_call_utils.py get_chain_id_from_headers):
Claude Code x-claude-code-session-id, Codex session-id + a codex_* User-Agent,
opencode x-session-id, anyone else x-litellm-session-id.
"""

import collections
import json
import socket
import sys
import time
import urllib.error
import urllib.request
import uuid

H = json.load(open(sys.argv[1]))
SELECTED = sys.argv[2:]
BASE = "http://localhost:4000"
KEY = "sk-affinity-test"
MOCK = H["mock_ip"]
PORTS = H["ports"]
GROUPS = H["groups"]
CLIENTS = {
    "claude-code": lambda s: {"x-claude-code-session-id": s, "user-agent": "claude-cli/2.5.0"},
    "codex": lambda s: {"session-id": s, "user-agent": "codex_cli_rs/0.90.0"},
    "opencode": lambda s: {"x-session-id": s, "x-session-affinity": s, "user-agent": "opencode/1.2.0"},
    "explicit": lambda s: {"x-litellm-session-id": s},
}
failures = 0


def call(headers, model):
    """Account that served the turn, or an error label (HTTP429, URLError, ...)."""
    body = {"model": model, "messages": [{"role": "user", "content": "hi"}]}
    request = urllib.request.Request(
        BASE + "/v1/chat/completions", json.dumps(body).encode(),
        {"content-type": "application/json", "authorization": f"Bearer {KEY}", **headers},
    )
    try:
        with urllib.request.urlopen(request, timeout=90) as response:
            content = json.load(response)["choices"][0]["message"]["content"]
        return content if content in PORTS else f"BAD:{content!r}"
    except urllib.error.HTTPError as error:
        return f"HTTP{error.code}"
    except urllib.error.URLError as error:
        return f"URLError:{error.reason}"
    except (TimeoutError, socket.timeout):
        return "timeout"
    except (OSError, ValueError, KeyError) as error:
        return f"{type(error).__name__}"


def is_account(result):
    return result in PORTS


def errors_of(results):
    return [r for r in results if not is_account(r)]


def inject(account, code, model):
    url = f"http://{MOCK}:{PORTS[account]}/fail?code={code}&model={model}"
    urllib.request.urlopen(urllib.request.Request(url, b"", method="POST"), timeout=10).read()


def verdict(name, level, detail):
    """level: True/False -> PASS/FAIL, or "LIMIT" / "INFO"."""
    global failures
    if level is True or level is False:
        failures += not level
        level = "PASS" if level else "FAIL"
    print(f"[{level}] {name}: {detail}", flush=True)


def new_session(client="claude-code"):
    sid = str(uuid.uuid4())
    return sid, CLIENTS[client](sid)


def first_account(headers, model, tries=5):
    """The session's home: the account of its first successful turn."""
    for _ in range(tries):
        result = call(headers, model)
        if is_account(result):
            return result
    raise SystemExit(f"[FAIL] {model}: no successful first turn")


# --- minimal Redis client (RESP over a socket), to read session pins --------

def redis(*args):
    with socket.create_connection((H["redis_ip"], 6379), timeout=5) as sock:
        payload = f"*{len(args)}\r\n" + "".join(f"${len(str(a).encode())}\r\n{a}\r\n" for a in args)
        sock.sendall(payload.encode())
        return _read(sock.makefile("rb"))


def _read(f):
    line = f.readline().rstrip(b"\r\n")
    kind, rest = line[:1], line[1:]
    if kind in (b"+", b"-"):
        return rest.decode()
    if kind == b":":
        return int(rest)
    if kind == b"$":
        n = int(rest)
        return None if n < 0 else f.read(n + 2)[:-2].decode()
    if kind == b"*":
        n = int(rest)
        return None if n < 0 else [_read(f) for _ in range(n)]
    raise ValueError(f"unexpected RESP reply {line!r}")


def pin(model, sid):
    """Account the session is pinned to in Redis, or None."""
    cursor, pattern = "0", f"deployment_affinity:v1:session:{model}:*:{sid}"
    while True:
        cursor, keys = redis("SCAN", cursor, "MATCH", pattern, "COUNT", 1000)
        if keys:
            value = redis("GET", keys[0])
            try:
                return json.loads(value)["model_id"].rsplit("@", 1)[1]
            except (TypeError, ValueError, KeyError, IndexError):
                return f"?{value}"
        if cursor == "0":
            return None


# --- checks ------------------------------------------------------------------

def check_sticky():
    # Every turn of a session on one account, for every client family.
    model, first, split, errors = GROUPS["main"], collections.Counter(), 0, []
    for client, headers_for in CLIENTS.items():
        for _ in range(10):
            headers = headers_for(str(uuid.uuid4()))
            results = [call(headers, model) for _ in range(12)]
            errors += errors_of(results)
            accounts = [r for r in results if is_account(r)]
            split += len(set(accounts)) > 1
            if accounts:
                first[accounts[0]] += 1
    verdict("sticky: 40 sessions x 12 turns", split == 0 and not errors,
            f"{split} sessions split, {len(errors)} client-visible errors {sorted(set(errors))}; "
            f"account of each session's first turn {dict(first)}")
    verdict("spread: new sessions use every account", len(first) == len(PORTS), dict(first))


def check_single_429():
    # One 429: only that turn moves; the session comes back to its account.
    model = GROUPS["single_429"]
    _, headers = new_session("codex")
    home = first_account(headers, model)
    inject(home, 429, model)
    blip = call(headers, model)
    inject(home, 0, model)
    after = [call(headers, model) for _ in range(5)]
    verdict("single 429", blip in PORTS and blip != home and after == [home] * 5,
            f"home {home}, failed turn -> {blip}, then {after}")


def check_401():
    # 401 from one account (broken trust policy as an HTTP 401): cooldown at
    # once, the session is re-pinned to one other account and stays there.
    model = GROUPS["auth_401"]
    _, headers = new_session("opencode")
    home = first_account(headers, model)
    inject(home, 401, model)
    during = [call(headers, model) for _ in range(5)]
    inject(home, 0, model)
    after = [call(headers, model) for _ in range(3)]
    served = during + after
    verdict("401 -> re-pin",
            not errors_of(served) and home not in served and len(set(served)) == 1,
            f"home {home}, during {during}, after fix {after}")


def check_sustained_500():
    # Sustained 5xx: settles on one other account once the failing one cools
    # down, and does not return after recovery (no second cache rebuild).
    model = GROUPS["sustained_500"]
    _, headers = new_session("claude-code")
    home = first_account(headers, model)
    inject(home, 500, model)
    during = [call(headers, model) for _ in range(8)]
    inject(home, 0, model)
    time.sleep(H["cooldown_time"] + 5)
    after = [call(headers, model) for _ in range(4)]
    verdict("sustained 500 -> re-pin, no ping-pong",
            not errors_of(during + after) and home not in after and len(set(after)) == 1,
            f"home {home}, during {during}, after recovery+cooldown {after}")


def check_wb():
    # No session id at all: the per-key group pins per key; normal groups do not.
    wb = collections.Counter(call({}, GROUPS["wb"]) for _ in range(20))
    verdict(f"{GROUPS['wb']} group: per-key pin without session id",
            len(wb) == 1 and not errors_of(wb), dict(wb))
    main = collections.Counter(call(new_session()[1], GROUPS["main"]) for _ in range(20))
    verdict("normal group not pinned per key", len(main) > 1 and not errors_of(main), dict(main))


def check_sustained_429():
    # H2: a retry after 429 may re-pick the failing account; only
    # enable_weighted_failover re-picks without the failed ids at the end.
    model, wf = GROUPS["sustained_429"], H["weighted_failover"]
    sid, headers = new_session("claude-code")
    home = first_account(headers, model)
    inject(home, 429, model)
    try:
        turns = [call(headers, model) for _ in range(30)]
        moved_to = pin(model, sid)
    finally:
        inject(home, 0, model)
    errors = errors_of(turns)
    used = collections.Counter(t for t in turns if is_account(t))
    detail = (f"enable_weighted_failover={wf}: home {home}, 30 turns, {len(errors)} client-visible "
              f"errors {sorted(set(errors))}, served by {dict(used)}, pin now {moved_to}")
    verdict("sustained 429 on the pinned account", (not errors) if wf else "INFO", detail)


def check_pin_stuck(name, code, group):
    # H3: 403 / connection errors never cool a deployment down, so the pin
    # never moves and every turn fails on home first, then fails over.
    model = GROUPS[group]
    sid, headers = new_session("claude-code")
    home = first_account(headers, model)
    inject(home, code, model)
    try:
        turns, pins = [], []
        for _ in range(10):
            turns.append(call(headers, model))
            pins.append(pin(model, sid))
    finally:
        inject(home, 0, model)
    errors = errors_of(turns)
    used = collections.Counter(t for t in turns if is_account(t))
    moved = any(p != home for p in pins)
    verdict(name, "LIMIT",
            f"home {home}, pin {'MOVED to ' + str(sorted(set(pins) - {home})) if moved else 'stayed on home'} "
            f"(per source: stays), {len(errors)}/10 turns reached the client as errors "
            f"{sorted(set(errors))}, served by {dict(used)}")


CHECKS = {
    "sticky": check_sticky,
    "single429": check_single_429,
    "auth401": check_401,
    "sustained500": check_sustained_500,
    "wb": check_wb,
    "sustained429": check_sustained_429,
    "forbidden403": lambda: check_pin_stuck("403 on the pinned account", 403, "forbidden_403"),
    "connerror": lambda: check_pin_stuck("connection error on the pinned account", -1, "conn_error"),
}

for check_name in SELECTED or CHECKS:
    try:
        CHECKS[check_name]()
    except SystemExit as stop:
        print(stop, flush=True)
        failures += 1
    except Exception as error:  # one broken check must not hide the others
        verdict(check_name, False, f"harness error {type(error).__name__}: {error}")

sys.exit(1 if failures else 0)
