"""Checks run by scale-test.sh from the mock container (stdlib only).

    python scale_client.py <phase> <state file> <instance ip>...

Every turn of a session goes to the next instance in the list (round robin),
the way the Service / Envoy spreads requests over pods. The account that served
each turn is the mock's reply. Phases:

    start   open 30 sessions x 8 turns over the given instances; record each
            session's account in the state file
    resume  4 more turns per recorded session over the given instances (after
            an instance was removed or a new one added); compare
"""

import collections
import itertools
import json
import sys
import urllib.error
import urllib.request
import uuid

PHASE, STATE, *IPS = sys.argv[1:]
CLIENTS = (
    lambda s: {"x-claude-code-session-id": s},
    lambda s: {"session-id": s, "user-agent": "codex_cli_rs/0.90.0"},
    lambda s: {"x-session-id": s, "x-opencode-session-id": s},
)
instances = itertools.cycle(IPS)


def call(sid, client):
    body = json.dumps({"model": "claude-sonnet-5-5", "messages": [{"role": "user", "content": "hi"}]})
    headers = {"content-type": "application/json", "authorization": "Bearer sk-scale-test", **CLIENTS[client](sid)}
    request = urllib.request.Request(f"http://{next(instances)}:4000/v1/chat/completions", body.encode(), headers)
    try:
        return json.load(urllib.request.urlopen(request, timeout=60))["choices"][0]["message"]["content"]
    except (urllib.error.URLError, OSError, ValueError, KeyError) as error:
        return f"ERR:{type(error).__name__}:{getattr(error, 'code', '')}"


def run(sessions, turns):
    seen = {sid: {call(sid, client) for _ in range(turns)} for sid, client in sessions}
    errors = sum(1 for accounts in seen.values() for a in accounts if a.startswith("ERR"))
    split = sum(1 for accounts in seen.values() if len(accounts) > 1)
    return seen, split, errors


if PHASE == "start":
    sessions = [(str(uuid.uuid4()), i % len(CLIENTS)) for i in range(30)]
    seen, split, errors = run(sessions, 8)
    spread = collections.Counter(min(a) for a in seen.values())
    print(f"{len(sessions)} sessions x 8 turns over {len(IPS)} instance(s): "
          f"{split} split, {errors} errors, account spread {dict(spread)}")
    json.dump({"sessions": sessions, "home": {sid: min(a) for sid, a in seen.items()}}, open(STATE, "w"))
    sys.exit(1 if split or errors else 0)

state = json.load(open(STATE))
seen, split, errors = run([tuple(s) for s in state["sessions"]], 4)
moved = sum(1 for sid, accounts in seen.items() if accounts != {state["home"][sid]})
print(f"resume over {len(IPS)} instance(s): {moved} sessions left their account, {split} split, {errors} errors")
sys.exit(1 if moved or split or errors else 0)
