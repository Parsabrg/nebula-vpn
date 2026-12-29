"""Settings an administrator changes from the panel, kept in the database.

Until now these came only from the environment, so closing public account
requests or changing the device limit new accounts get meant editing
`compose.env` on the server and recreating the API -- and account requests
could not be closed at all. The `settings` table was made for this and sat
unused. A value never saved falls back to the environment's
(`NEBULA_DEFAULT_DEVICE_LIMIT`), so nothing changes until an admin changes it.
"""

from dataclasses import dataclass
from typing import cast
from uuid import uuid4

from fastapi import APIRouter, HTTPException, Request, Response, status
from pydantic import BaseModel, Field
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from nebula_api.auth.admin_authorization import authorize_admin_mutation, require_admin_session
from nebula_api.auth.audit import add_audit_event
from nebula_api.auth.http import apply_auth_response_headers
from nebula_api.db.engine import SessionFactory
from nebula_api.models.operations import Setting
from nebula_api.models.types import AdminRole
from nebula_api.settings import Settings
from nebula_api.usage.daily import DAILY_TRAFFIC_KEY, forget_all

REQUESTS_KEY = "account_requests_enabled"
DEVICE_LIMIT_KEY = "default_device_limit"
DNS_TUNNEL_KEY = "new_server_dns_tunnel"


@dataclass(frozen=True)
class DeploymentSettings:
    account_requests_enabled: bool
    default_device_limit: int
    new_server_dns_tunnel: bool
    daily_traffic: bool


async def read(session: AsyncSession, settings: Settings) -> DeploymentSettings:
    rows = {
        row.key: row
        for row in (
            await session.scalars(
                select(Setting).where(
                    Setting.key.in_(
                        (REQUESTS_KEY, DEVICE_LIMIT_KEY, DNS_TUNNEL_KEY, DAILY_TRAFFIC_KEY)
                    )
                )
            )
        ).all()
    }
    requests = rows.get(REQUESTS_KEY)
    limit = rows.get(DEVICE_LIMIT_KEY)
    tunnel = rows.get(DNS_TUNNEL_KEY)
    daily = rows.get(DAILY_TRAFFIC_KEY)
    return DeploymentSettings(
        account_requests_enabled=(
            requests.boolean_value
            if requests is not None and requests.boolean_value is not None
            else True
        ),
        default_device_limit=(
            limit.integer_value
            if limit is not None and limit.integer_value is not None
            else settings.default_device_limit
        ),
        new_server_dns_tunnel=(
            tunnel.boolean_value
            if tunnel is not None and tunnel.boolean_value is not None
            else settings.new_server_dns_tunnel
        ),
        daily_traffic=(
            daily.boolean_value
            if daily is not None and daily.boolean_value is not None
            else settings.daily_traffic
        ),
    )


router = APIRouter(prefix="/v1/admin/settings", tags=["admin-settings"])


class SettingsBody(BaseModel):
    account_requests_enabled: bool
    # The settings table's own range; a user's limit is set on their page.
    default_device_limit: int = Field(ge=1, le=100)
    # Left out (a panel from before it): unchanged.
    new_server_dns_tunnel: bool | None = None
    # Left out: unchanged. The panel sends it only from its own switch, because
    # turning it off deletes what was kept.
    daily_traffic: bool | None = None


def _sessions(request: Request) -> SessionFactory:
    sessions = getattr(request.app.state, "dns_tunnel_sessions", None)
    if sessions is None:
        raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE)
    return cast(SessionFactory, sessions)


def _body(current: DeploymentSettings) -> SettingsBody:
    return SettingsBody(
        account_requests_enabled=current.account_requests_enabled,
        default_device_limit=current.default_device_limit,
        new_server_dns_tunnel=current.new_server_dns_tunnel,
        daily_traffic=current.daily_traffic,
    )


@router.get("", response_model=SettingsBody)
async def get_settings(request: Request, response: Response) -> SettingsBody:
    await require_admin_session(request)
    async with _sessions(request)() as session:
        current = await read(session, cast(Settings, request.app.state.settings))
    apply_auth_response_headers(response)
    return _body(current)


@router.post("", response_model=SettingsBody)
async def save_settings(
    payload: SettingsBody, request: Request, response: Response
) -> SettingsBody:
    """Owners only, with a fresh code: closing sign-ups or raising every new
    account's limit is a deployment decision."""

    principal = await authorize_admin_mutation(
        request, allowed_roles=frozenset({AdminRole.OWNER}), require_step_up=True
    )
    settings = cast(Settings, request.app.state.settings)
    async with _sessions(request)() as session:
        current = await read(session, settings)
        wanted = {
            REQUESTS_KEY: (
                current.account_requests_enabled,
                payload.account_requests_enabled,
            ),
            DEVICE_LIMIT_KEY: (current.default_device_limit, payload.default_device_limit),
        }
        if payload.new_server_dns_tunnel is not None:
            wanted[DNS_TUNNEL_KEY] = (
                current.new_server_dns_tunnel,
                payload.new_server_dns_tunnel,
            )
        if payload.daily_traffic is not None:
            wanted[DAILY_TRAFFIC_KEY] = (current.daily_traffic, payload.daily_traffic)
        for key, (was, now) in wanted.items():
            if was == now:
                continue
            row = await session.scalar(select(Setting).where(Setting.key == key))
            if row is None:
                row = Setting(id=uuid4(), key=key)
                session.add(row)
            if isinstance(now, bool):
                row.value_type, row.boolean_value, row.integer_value = "boolean", now, None
            else:
                row.value_type, row.integer_value, row.boolean_value = "integer", now, None
            row.updated_by_admin_id = principal.admin_id
            await session.flush()
            add_audit_event(
                session,
                actor_kind="admin",
                actor_id=principal.admin_id,
                target_kind="setting",
                target_id=row.id,
                event_code="setting_changed",
                outcome="succeeded",
                request_id=uuid4(),
                reason_code=key,
            )
            if key == DAILY_TRAFFIC_KEY and not now:
                await forget_all(session)
        await session.commit()
        saved = await read(session, settings)
    apply_auth_response_headers(response)
    return _body(saved)
