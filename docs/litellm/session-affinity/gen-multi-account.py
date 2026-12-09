#!/usr/bin/env python3
"""gen-multi-account.py — expand the single-account model_list of values.yaml
into one deployment per (model, Bedrock account) for session affinity.

Why: ../session-affinity.md pins a session to a deployment, and a deployment is
one (model, account) pair. With M models and N accounts that is M x N entries
that must stay identical except for the account credentials and the id. Written
by hand (litellm-config.yaml) they drift: a price edited in values.yaml is not
copied to every account, a new account misses a model, an id is mistyped. The
YAML-anchor shortcut is worse: when a model template merges one account and is
then merged with another, PyYAML silently keeps the FIRST account's role, so
every "account" is the same account (doc §5.1). This script is the one source:
it copies litellm_params and model_info verbatim from values.yaml, adds the
account block, and writes plain expanded YAML with no anchors or merge keys.

Per (model, account) it emits:
  litellm_params: <everything from values.yaml>
    aws_role_name:    os.environ/BEDROCK_ROLE_ARN_<ACCOUNT>  (acct-a -> A, prod1 -> PROD1)
    aws_external_id:  os.environ/BEDROCK_EXTERNAL_ID
    aws_session_name: litellm-<account>    (shows up in that account's CloudTrail)
    weight: 1                              (share of NEW sessions; tune per quota)
  model_info: {id: <model_name>@<account>, <everything from values.yaml>}

model_info.id is fixed on purpose: a session pin stores it, and LiteLLM's
automatic id is a hash of litellm_params, so any price edit would re-shuffle
every live session once. Renaming an account therefore moves its sessions.

router_settings is read from litellm-config.yaml next to this script (the block
affinity-test.sh validates), not hard-coded here. model_group_affinity_config
is rewritten to list exactly the wb-<model> groups requested with --wb-group:
a group listed there that has no deployments would be dead config, and a wb-
group missing from it would get session_affinity only, not per-key stickiness.
The prefix is "wb-", not "wb/": some clients (WorkBuddy, clients.md) reject a
'/' in a model name.

Credentials are never written: the role ARNs and the external id are env vars
from the litellm-env Secret (doc §4).

  ./gen-multi-account.py                                   # acct-a,b,c -> stdout
  ./gen-multi-account.py --accounts acct-a,acct-b,acct-c,acct-d,acct-e -o out.yaml
  ./gen-multi-account.py --models claude-sonnet-5-5,gpt-6.1-sol --wb-group claude-sonnet-5-5

Merge the output's proxy_config.model_list and router_settings into the
proxy_config of values.yaml (or the stack's LiteLLMValues); the rest of
proxy_config stays as it is.
"""

import argparse
import copy
import os
import re
import shlex
import sys

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_VALUES = os.path.join(HERE, "..", "..", "..", "values.yaml")
DEFAULT_ROUTER_SRC = os.path.join(HERE, "litellm-config.yaml")
DEFAULT_ACCOUNTS = "acct-a,acct-b,acct-c"
CHAT_MODES = ("chat", "responses")
# Used for a wb- group when litellm-config.yaml has no entry to copy from.
DEFAULT_WB_CHECKS = ["deployment_affinity", "session_affinity"]
# Per-key groups are named wb-<model>; no "/" (WorkBuddy rejects it, clients.md).
WB_PREFIX = "wb-"
ACCOUNT_KEYS = ("aws_role_name", "aws_external_id", "aws_session_name", "weight")
# Also a valid STS RoleSessionName and env var suffix once upper-cased.
ACCOUNT_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]*$")


class NoAliasDumper(yaml.SafeDumper):
    """Plain expanded YAML: never emit &anchors / *aliases."""

    def ignore_aliases(self, data):
        return True


def die(msg):
    sys.exit(f"gen-multi-account.py: error: {msg}")


def split_csv(value):
    return [v.strip() for v in value.split(",") if v.strip()] if value else []


def account_env(account):
    # Same names as litellm-config.yaml / iam.md: a leading "acct-" is dropped
    # (acct-a -> BEDROCK_ROLE_ARN_A), anything else is upper-cased (prod1 -> _PROD1).
    name = account[len("acct-"):] if account.startswith("acct-") else account
    return "BEDROCK_ROLE_ARN_" + name.upper().replace("-", "_")


def parse_args():
    p = argparse.ArgumentParser(
        description="Expand values.yaml model_list into one deployment per "
                    "(model, Bedrock account) for LiteLLM session affinity.")
    p.add_argument("values", nargs="?", default=DEFAULT_VALUES,
                   help="values.yaml to read proxy_config.model_list from "
                        "(default: ../../../values.yaml relative to this script)")
    p.add_argument("--accounts", default=DEFAULT_ACCOUNTS,
                   help=f"comma-separated account names (default: {DEFAULT_ACCOUNTS})")
    p.add_argument("--models", default="",
                   help="comma-separated model_name filter (default: every chat/"
                        "responses model with aws_region_name)")
    p.add_argument("--include-embeddings", action="store_true",
                   help="also expand embedding models")
    p.add_argument("--wb-group", action="append", default=[], metavar="MODEL",
                   help="add a wb-MODEL duplicate group with per-key affinity "
                        "(repeatable; MODEL must be among the selected models)")
    p.add_argument("--router-settings-from", default=DEFAULT_ROUTER_SRC,
                   metavar="FILE",
                   help="YAML file whose router_settings is copied "
                        "(default: litellm-config.yaml next to this script)")
    p.add_argument("-o", "--output", help="write here instead of stdout")
    return p.parse_args()


def load_yaml(path):
    try:
        with open(path) as f:
            return yaml.safe_load(f)
    except OSError as e:
        die(f"cannot read {path}: {e}")


def select_models(model_list, wanted, include_embeddings):
    modes = CHAT_MODES + (("embedding",) if include_embeddings else ())
    by_name = {}
    for m in model_list:
        name = m["model_name"]
        if name in by_name:
            die(f"model_name {name!r} appears twice in values.yaml; expected one "
                "single-account entry per model")
        by_name[name] = m

    def eligible(m):
        params = m.get("litellm_params") or {}
        mode = (m.get("model_info") or {}).get("mode")
        if "aws_region_name" not in params:
            return "has no aws_region_name (not a Bedrock model)"
        if mode not in modes:
            hint = " (add --include-embeddings)" if mode == "embedding" else ""
            return f"has mode {mode!r}{hint}"
        return None

    if not wanted:
        return [m for m in model_list if eligible(m) is None]
    selected = []
    for name in dict.fromkeys(wanted):
        if name not in by_name:
            die(f"--models: {name!r} is not in values.yaml "
                f"(known: {', '.join(by_name)})")
        reason = eligible(by_name[name])
        if reason:
            die(f"--models: {name!r} {reason}")
        selected.append(by_name[name])
    return selected


def deployment(src, group, account):
    params = copy.deepcopy(src.get("litellm_params") or {})
    clash = [k for k in ACCOUNT_KEYS if k in params]
    if clash:
        die(f"{src['model_name']}: values.yaml already sets {', '.join(clash)}; "
            "the account block owns these keys")
    params.update(
        aws_role_name=f"os.environ/{account_env(account)}",
        aws_external_id="os.environ/BEDROCK_EXTERNAL_ID",
        aws_session_name=f"litellm-{account}",
        weight=1,
    )
    info = {"id": f"{group}@{account}"}
    for k, v in copy.deepcopy(src.get("model_info") or {}).items():
        if k != "id":
            info[k] = v
    return {"model_name": group, "litellm_params": params, "model_info": info}


def router_settings(src_path, wb_groups):
    cfg = load_yaml(src_path) or {}
    router = copy.deepcopy(cfg.get("router_settings"))
    if not isinstance(router, dict):
        die(f"{src_path} has no router_settings mapping")
    old = router.pop("model_group_affinity_config", None) or {}
    # Non-wb overrides in the source are kept; wb- entries follow --wb-group.
    new = {g: v for g, v in old.items() if not g.startswith(WB_PREFIX)}
    template = next((v for g, v in old.items() if g.startswith(WB_PREFIX)),
                    DEFAULT_WB_CHECKS)
    for g in wb_groups:
        new[g] = copy.deepcopy(old.get(g, template))
    if new:
        # Same position as in litellm-config.yaml: right after the checks.
        ordered = {}
        for k, v in router.items():
            ordered[k] = v
            if k == "optional_pre_call_checks":
                ordered["model_group_affinity_config"] = new
        ordered.setdefault("model_group_affinity_config", new)
        router = ordered
    return router


def main():
    args = parse_args()

    accounts = split_csv(args.accounts)
    if len(accounts) < 2:
        die("--accounts needs at least two accounts (affinity across one "
            "account is a no-op)")
    for a in accounts:
        if not ACCOUNT_RE.match(a):
            die(f"--accounts: {a!r} must match {ACCOUNT_RE.pattern}")
    if len(set(accounts)) != len(accounts):
        die("--accounts: duplicate account name")
    envs = [account_env(a) for a in accounts]
    if len(set(envs)) != len(envs):
        die(f"--accounts: names collide as env vars: {', '.join(envs)}")

    values = load_yaml(args.values) or {}
    model_list = (values.get("proxy_config") or {}).get("model_list")
    if not model_list:
        die(f"{args.values} has no proxy_config.model_list")
    models = select_models(model_list, split_csv(args.models),
                           args.include_embeddings)
    if not models:
        die("no model selected")

    selected = {m["model_name"]: m for m in models}
    wb_models = list(dict.fromkeys(args.wb_group))
    for name in wb_models:
        if name not in selected:
            die(f"--wb-group: {name!r} is not among the selected models")
    wb_groups = [f"{WB_PREFIX}{name}" for name in wb_models]

    out_models = [deployment(m, m["model_name"], a) for m in models for a in accounts]
    out_models += [deployment(selected[n], f"{WB_PREFIX}{n}", a)
                   for n in wb_models for a in accounts]

    doc = {"proxy_config": {
        "model_list": out_models,
        "router_settings": router_settings(args.router_settings_from, wb_groups),
    }}

    cmd = shlex.join(["gen-multi-account.py"] + sys.argv[1:])
    header = (
        f"# GENERATED by gen-multi-account.py — do not edit by hand. Command: {cmd}\n"
        f"# {len(models)} models x {len(accounts)} accounts"
        f" ({', '.join(accounts)})"
        + (f" + wb groups {', '.join(wb_groups)}" if wb_groups else "")
        + f" = {len(out_models)} deployments.\n"
        "# Role ARNs from env: " + ", ".join(envs) + ", BEDROCK_EXTERNAL_ID.\n"
    )
    body = yaml.dump(doc, Dumper=NoAliasDumper, sort_keys=False,
                     allow_unicode=True, width=1000)
    text = header + body
    if args.output:
        with open(args.output, "w") as f:
            f.write(text)
    else:
        sys.stdout.write(text)


if __name__ == "__main__":
    main()
