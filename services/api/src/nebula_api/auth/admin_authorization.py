"""Admin session/CSRF/role gates shared by every admin route module.

`require_admin_session` is also the router-level dependency on every admin
router (main.py), so a route that forgets its own call is still closed.
"""

import hmac
from typing import NoReturn, cast

from fastapi import HTTPException, Request, status

from nebula_api.app_state import service_from
from nebula_api.auth.admin_service import AdminAuthService, AdminPrincipal
from nebula_api.auth.http import (
    require_allowed_origin,
    require_json_request,
    stage_admin_csrf_replacement,
)
from nebula_api.auth.redis_state import AuthStateUnavailable
from nebula_api.auth.user_service import AuthenticationRejected
from nebula_api.models.types import AdminRole
from nebula_api.settings import Settings

STEP_UP_REQUIRED_DETAIL = "step_up_required"


def _admin_auth_service(request: Request) -> AdminAuthService:
    return service_from(
        request, "admin_auth_service", AdminAuthService, "Authentication is temporarily unavailable"
    )


def _settings(request: Request) -> Settings:
    return cast(Settings, request.app.state.settings)


def _raise_admin_auth_error(error: Exception) -> NoReturn:
    if isinstance(error, AuthStateUnavailable):
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Authentication is temporarily unavailable",
        ) from None
    raise HTTPException(
        status_code=status.HTTP_401_UNAUTHORIZED,
        detail="Authentication was not accepted",
    ) from None


async def require_admin_session(request: Request) -> AdminPrincipal:
    """Any authenticated admin, any role. No origin/CSRF check (GET-safe)."""

    # The router-level dependency (main.py) and the handler both ask; the
    # second is answered from the first, not another Redis and database read.
    cached = getattr(request.state, "admin_principal", None)
    if cached is not None:
        return cast(AdminPrincipal, cached)
    settings = _settings(request)
    session_token = request.cookies.get(settings.admin_cookie_name, "")
    if not session_token:
        _raise_admin_auth_error(AuthenticationRejected())
    try:
        principal = await _admin_auth_service(request).principal(session_token)
    except (AuthenticationRejected, AuthStateUnavailable) as error:
        _raise_admin_auth_error(error)
    request.state.admin_principal = principal
    return principal


async def authorize_admin_mutation(
    request: Request,
    *,
    allowed_roles: frozenset[AdminRole] = frozenset(AdminRole),
    require_step_up: bool = False,
) -> AdminPrincipal:
    """Origin + JSON + CSRF-rotate + role gate, optionally requiring step-up MFA.

    Raises 403 with detail "step_up_required" when `require_step_up` is True
    and the admin's current session has not freshly stepped up, so the
    frontend can distinguish this from a generic denial and prompt for MFA
    rather than showing an opaque failure.
    """

    settings = _settings(request)
    require_allowed_origin(request, settings)
    require_json_request(request)
    session_token = request.cookies.get(settings.admin_cookie_name, "")
    if not session_token:
        _raise_admin_auth_error(AuthenticationRejected())
    header_token = request.headers.get("x-csrf-token", "")
    cookie_token = request.cookies.get(settings.admin_csrf_cookie_name, "")
    if not header_token or not cookie_token or not hmac.compare_digest(header_token, cookie_token):
        _raise_admin_auth_error(AuthenticationRejected())
    admin_service = _admin_auth_service(request)
    try:
        replacement = await admin_service.validate_and_rotate_csrf(session_token, header_token)
        # Staged the moment the old token is spent, before any refusal below.
        # Staged only on success, a mutation refused for step-up spent the
        # token and sent no replacement: the session's next request -- the
        # step-up verification itself -- carried a token nothing would accept,
        # and every correct code was refused.
        stage_admin_csrf_replacement(request, replacement)
        principal = await admin_service.principal(session_token)
    except (AuthenticationRejected, AuthStateUnavailable) as error:
        _raise_admin_auth_error(error)
    if principal.role not in allowed_roles:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN, detail="Request denied")
    if require_step_up and not principal.step_up:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN, detail=STEP_UP_REQUIRED_DETAIL)
    return principal
