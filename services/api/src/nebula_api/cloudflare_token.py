"""The Cloudflare API token from the admin panel.

With a token the control plane makes the deployment's DNS records, the CDN
route's rules, and a joining server's own name (dns_provider.py). The
installer keeps one in the secrets folder (NEBULA_CLOUDFLARE_DNS_TOKEN);
saved here, it is used instead, sealed like the email password
(mail_settings.py) under its own purpose. Before it is saved it is tried:
Cloudflare lists the zones it can see, which every working token can do.
"""

from typing import Literal
from uuid import UUID, uuid4

from cryptography.exceptions import InvalidTag
from fastapi import APIRouter, HTTPException, Request, Response, status
from pydantic import BaseModel, ConfigDict, Field
from sqlalchemy import delete, select
from sqlalchemy.ext.asyncio import AsyncSession

from nebula_api.auth.admin_authorization import authorize_admin_mutation, require_admin_session
from nebula_api.auth.audit import add_audit_event
from nebula_api.auth.http import apply_auth_response_headers
from nebula_api.db.engine import SessionFactory, create_session_factory
from nebula_api.dns_provider import ProviderError, token, zones
from nebula_api.mail_settings import decrypt_secret, encrypt_secret, load_key
from nebula_api.models.operations import CloudflareToken
from nebula_api.models.types import AdminRole
from nebula_api.settings import Settings

SECRET_PURPOSE = b"nebula:cloudflare-token:v1"

router = APIRouter(prefix="/v1/admin/dns-records/token", tags=["admin-dns-records"])
# Owners only: the token can point every name of the deployment elsewhere.
_ROLES = frozenset({AdminRole.OWNER})


class TokenChoice(BaseModel):
    model_config = ConfigDict(extra="forbid")

    token: str = Field(min_length=20, max_length=400, pattern=r"^[!-~]+$")


class TokenView(BaseModel):
    # "panel": saved here; "installer": the secrets folder's; None: no token.
    source: Literal["panel", "installer"] | None
    key_ready: bool


class Saved(BaseModel):
    zones: list[str]


def _key(settings: Settings) -> bytes | None:
    try:
        return load_key(settings)
    except (OSError, ValueError):
        return None


async def current_token(settings: Settings, sessions: SessionFactory) -> str | None:
    """The panel's token, else the installer's, else None."""

    async with sessions() as session:
        row = await session.scalar(select(CloudflareToken))
    key = _key(settings)
    if row is not None and key is not None:
        try:
            return decrypt_secret(key, row.secret, SECRET_PURPOSE)
        except (ValueError, InvalidTag):
            pass  # A settings key that changed: the installer's still works.
    return token(settings)


async def request_token(request: Request) -> str | None:
    """current_token for a route; the installer's alone without a database."""

    settings: Settings = request.app.state.settings
    engine = getattr(request.app.state, "database_engine", None)
    if engine is None:
        return token(settings)
    return await current_token(settings, create_session_factory(engine))


def _sessions(request: Request) -> SessionFactory:
    engine = getattr(request.app.state, "database_engine", None)
    if engine is None:
        raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE)
    return create_session_factory(engine)


@router.get("", response_model=TokenView)
async def get_token(request: Request, response: Response) -> TokenView:
    await require_admin_session(request)
    settings: Settings = request.app.state.settings
    async with _sessions(request)() as session:
        saved = await session.scalar(select(CloudflareToken.id))
    apply_auth_response_headers(response)
    return TokenView(
        source="panel" if saved else "installer" if token(settings) else None,
        key_ready=_key(settings) is not None,
    )


@router.post("", response_model=Saved)
async def save_token(choice: TokenChoice, request: Request, response: Response) -> Saved:
    """Step-up. Tried at Cloudflare first; one that sees no zone is refused."""

    principal = await authorize_admin_mutation(request, allowed_roles=_ROLES, require_step_up=True)
    settings: Settings = request.app.state.settings
    key = _key(settings)
    if key is None:
        raise HTTPException(status_code=status.HTTP_409_CONFLICT, detail="settings_key_missing")
    try:
        seen = await zones(choice.token)
    except ProviderError as error:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_CONTENT,
            detail="token_rejected",
        ) from error
    if not seen:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_CONTENT, detail="token_sees_no_zone"
        )
    sealed = encrypt_secret(key, settings.settings_key_version, choice.token, SECRET_PURPOSE)
    async with _sessions(request)() as session:
        row = await session.scalar(select(CloudflareToken).with_for_update())
        if row is None:
            session.add(
                CloudflareToken(
                    id=uuid4(),
                    singleton=True,
                    secret=sealed,
                    updated_by_admin_id=principal.admin_id,
                )
            )
        else:
            row.secret, row.updated_by_admin_id = sealed, principal.admin_id
        _audit(session, principal.admin_id, "cloudflare_token_saved")
        await session.commit()
    apply_auth_response_headers(response)
    return Saved(zones=seen)


@router.post("/reset", status_code=status.HTTP_204_NO_CONTENT)
async def reset_token(request: Request, response: Response) -> Response:
    """Back to the installer's token, if it has one; the saved one is deleted."""

    principal = await authorize_admin_mutation(request, allowed_roles=_ROLES, require_step_up=True)
    async with _sessions(request)() as session:
        await session.execute(delete(CloudflareToken))
        _audit(session, principal.admin_id, "cloudflare_token_reset")
        await session.commit()
    apply_auth_response_headers(response)
    return Response(status_code=status.HTTP_204_NO_CONTENT, headers=dict(response.headers))


def _audit(session: AsyncSession, admin_id: UUID, reason: str) -> None:
    add_audit_event(
        session,
        actor_kind="admin",
        actor_id=admin_id,
        target_kind="setting",
        target_id=admin_id,
        event_code="setting_changed",
        outcome="succeeded",
        request_id=uuid4(),
        reason_code=reason,
    )
