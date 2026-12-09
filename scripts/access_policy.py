"""Access policy of the base LiteLLM: a read-only master key, a public model list.

1. The model list is public. GET /v1/models and GET /models (the OpenAI listing:
   names only) answer without any credential, so clients and tools can discover
   what to call before they hold a key. LiteLLM's own `general_settings.public_routes`
   is an Enterprise feature (ignored unless premium_user), so this module extends
   the check both auth stages call, `route_in_additonal_public_routes`, instead.
   /v1/models/{id}, /model/info and everything else still need a key.

2. The master key is read-only.

Why: a request authenticated with the master key is attributed to the built-in
`litellm_proxy_master_key` alias, not to a virtual key, so its spend is not tied
to any key / team / budget — usage through it is invisible in the per-key
statistics. Every model call must therefore go through a virtual key created in
the admin UI, and the master key keeps only:

  - UI login (POST /login, /v2/login are public routes; the UI then works with
    the short-lived session key that login mints, which this guard does not touch);
  - read-only GET/HEAD on management and statistics routes (/spend/*, /key/info,
    /model/info, /global/*, /health, ...).

Denied for the master key, with 403: every LLM / pass-through route (chat,
embeddings, images, audio, responses, /bedrock/*, realtime, ...) regardless of
method, and every non-GET management call — /key/generate, /key/regenerate,
/key/update, /user/new, /model/new, ... — i.e. it can no longer mint keys.

How: LiteLLM has no per-route policy for the master key, and custom_auth would
replace its whole auth chain. Instead this module wraps the internal auth
builder that every HTTP, WebSocket and MCP entry point funnels through, and
checks its *result*: a master-key login is the only identity whose api_key is
the master-key alias, whichever header carried the key.

3. In-cluster media URLs. LiteLLM's SSRF guard refuses user-supplied URLs
   (image_url, audio/file URLs) that resolve to a private address, which every
   *.svc.cluster.local Service does. `litellm_settings.user_url_allowed_hosts`
   lifts that per host, but only by exact `host` / `host:port`. This module adds
   a suffix form: an entry `*.svc.cluster.local` allows any host ending in
   `.svc.cluster.local` (any port). Exact entries keep LiteLLM's meaning, and a
   matched host is still resolved and pinned to its IP — only the private-range
   check is skipped.

Loaded through litellm_settings.callbacks (imported while config.yaml is read,
before the first request). Coupled to the pinned image (litellm.image.tag): the
import fails loudly — the pod does not start — if those internals move.
"""

import litellm
from litellm._logging import verbose_proxy_logger
from litellm.litellm_core_utils import url_utils as _url_utils
from litellm.constants import LITELLM_PROXY_MASTER_KEY_ALIAS
from litellm.integrations.custom_logger import CustomLogger
from litellm.proxy._types import LitellmUserRoles, ProxyException, UserAPIKeyAuth
from litellm.proxy.auth import user_api_key_auth as _auth
from litellm.proxy.auth.route_checks import RouteChecks

_READ_METHODS = frozenset({"GET", "HEAD", "OPTIONS"})
PUBLIC_ROUTES = frozenset({"/v1/models", "/models"})


def _deny(route: str, why: str) -> ProxyException:
    return ProxyException(
        message=f"master key is read-only: {why} ({route}). Use a virtual key created in the admin UI.",
        type="auth_error",
        param="api_key",
        code=403,
    )


def _check(request, user_api_key_dict) -> None:
    if getattr(user_api_key_dict, "api_key", None) != LITELLM_PROXY_MASTER_KEY_ALIAS:
        return
    route = _auth.get_request_route(request=request)
    method = (request.scope.get("method") or "").upper()
    # The model list is public anyway; v1.113.0 counts /v1/models as an LLM
    # route, which would refuse the master key the read everyone else gets.
    if route in PUBLIC_ROUTES and method in _READ_METHODS:
        return
    if RouteChecks.is_llm_api_route(route=route):
        raise _deny(route, "model calls need a virtual key")
    # The WebSocket path builds a synthetic scope without "method"; it only
    # serves realtime (an LLM route, refused above), so treat it as a write.
    if method not in _READ_METHODS:
        raise _deny(route, f"{method or 'non-HTTP'} is not allowed")


_is_public = _auth.route_in_additonal_public_routes
if not getattr(_is_public, "_access_policy", False):

    def _public_route(current_route: str) -> bool:
        return current_route in PUBLIC_ROUTES or _is_public(current_route=current_route)

    _public_route._access_policy = True  # type: ignore[attr-defined]
    _auth.route_in_additonal_public_routes = _public_route

# v1.106.0 renamed the builder to user_api_key_auth_builder and left
# _user_api_key_auth_builder as an alias that nothing in the module calls, so
# wrapping only the old name silently left the master key with full access.
# Wrap whichever is the real one and point both names at the wrapper.
_BUILDER_NAMES = ("user_api_key_auth_builder", "_user_api_key_auth_builder")
_builder = getattr(_auth, "user_api_key_auth_builder", None) or _auth._user_api_key_auth_builder
if not getattr(_builder, "_access_policy", False):

    def _is_auth_failure(error: Exception) -> bool:
        code = getattr(error, "code", None) or getattr(error, "status_code", None)
        return str(code) == "401"

    async def _guarded_builder(*args, **kwargs):
        request = kwargs.get("request", args[0] if args else None)
        try:
            result = await _builder(*args, **kwargs)
        except Exception as error:
            # v1.113.0 decides public routes in Rust (RustAuth.plan) from the
            # built-in list and an enterprise-only general_settings.public_routes;
            # the route_in_additonal_public_routes patch above is no longer
            # consulted there, so PUBLIC_ROUTES answered 401. Give an
            # unauthenticated read of them the identity RustPlan.Public returns.
            # On v1.106.6 the builder already returns early for them and this
            # never runs.
            route = _auth.get_request_route(request=request) if request is not None else None
            method = ((request.scope.get("method") if request is not None else "") or "").upper()
            if route in PUBLIC_ROUTES and method in _READ_METHODS and _is_auth_failure(error):
                return UserAPIKeyAuth(user_role=LitellmUserRoles.INTERNAL_USER_VIEW_ONLY)
            raise
        _check(request, result)
        return result

    _guarded_builder._access_policy = True  # type: ignore[attr-defined]
    for _name in _BUILDER_NAMES:
        if hasattr(_auth, _name):
            setattr(_auth, _name, _guarded_builder)
    verbose_proxy_logger.warning(
        "access_policy: master key read-only; public routes: %s", ", ".join(sorted(PUBLIC_ROUTES))
    )


_host_allowed = _url_utils._is_host_allowlisted
if not getattr(_host_allowed, "_access_policy", False):

    def _wildcard_host_allowed(hostname: str, effective_port: int) -> bool:
        if _host_allowed(hostname, effective_port):
            return True
        host = hostname.lower().rstrip(".")
        return any(
            entry.startswith("*.") and host.endswith(entry[1:].lower().rstrip("."))
            for entry in litellm.user_url_allowed_hosts or []
        )

    _wildcard_host_allowed._access_policy = True  # type: ignore[attr-defined]
    _url_utils._is_host_allowlisted = _wildcard_host_allowed


class MasterKeyGuard(CustomLogger):
    """Second line of defence on the LLM call path itself."""

    async def async_pre_call_hook(self, user_api_key_dict, cache, data, call_type):
        if getattr(user_api_key_dict, "api_key", None) == LITELLM_PROXY_MASTER_KEY_ALIAS:
            raise ProxyException(
                message="master key cannot call models. Use a virtual key created in the admin UI.",
                type="auth_error",
                param="api_key",
                code=403,
            )
        return data


proxy_handler_instance = MasterKeyGuard()
