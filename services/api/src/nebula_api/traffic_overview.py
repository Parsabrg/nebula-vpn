"""What the panel's Overview shows about traffic: who is online now, read
live and never saved, and each server's daily totals when that is turned on."""

from datetime import UTC, date, datetime
from typing import Any, Literal, cast
from uuid import UUID

from fastapi import APIRouter, HTTPException, Request, Response, status
from sqlalchemy import select

from nebula_api.app_state import service_from
from nebula_api.auth.admin_authorization import require_admin_session
from nebula_api.auth.http import apply_auth_response_headers
from nebula_api.auth.schemas import AuthModel
from nebula_api.db.engine import SessionFactory
from nebula_api.models.topology import VPNServer
from nebula_api.models.types import RUNNING_SERVER_STATES
from nebula_api.relays import ServerReads
from nebula_api.settings import Settings
from nebula_api.usage.daily import daily_traffic, is_on
from nebula_api.usage.service import UsageService

router = APIRouter(prefix="/v1/admin/traffic", tags=["admin-traffic"])


class OnlineResponse(AuthModel):
    online: int
    # Running servers whose counters were not read lately: people on them are
    # not in the number.
    unread_servers: list[str]


class TrafficServer(AuthModel):
    id: UUID
    name: str


class TrafficDay(AuthModel):
    day: date
    server_id: UUID
    # From the server's side: received is what people uploaded.
    received_bytes: int
    sent_bytes: int


class DailyTrafficResponse(AuthModel):
    enabled: bool
    # The day, in UTC, that is still being counted.
    today: date
    servers: list[TrafficServer]
    items: list[TrafficDay]


def _sessions(request: Request) -> SessionFactory:
    sessions = getattr(request.app.state, "dns_tunnel_sessions", None)
    if sessions is None:
        raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE)
    return cast(SessionFactory, sessions)


@router.get("/online", response_model=OnlineResponse)
async def online_now(request: Request, response: Response) -> OnlineResponse:
    await require_admin_session(request)
    usage = service_from(request, "usage_service", UsageService)
    reads: ServerReads | None = getattr(request.app.state, "server_reads", None)
    async with _sessions(request)() as session:
        running = (
            await session.execute(
                select(VPNServer.code, VPNServer.display_name)
                .where(VPNServer.state.in_(RUNNING_SERVER_STATES))
                .order_by(VPNServer.display_name)
            )
        ).all()
    read = await reads.lately([code for code, _name in running]) if reads else set()
    online = await usage.online_users(datetime.now(UTC))
    apply_auth_response_headers(response)
    return OnlineResponse(
        online=len(online), unread_servers=[name for code, name in running if code not in read]
    )


@router.get("/daily", response_model=DailyTrafficResponse)
async def traffic_by_day(
    request: Request, response: Response, days: Literal["7", "30", "90"] = "30"
) -> DailyTrafficResponse:
    await require_admin_session(request)
    settings = cast(Settings, request.app.state.settings)
    now = datetime.now(UTC)
    servers: list[Any] = []
    rows = []
    async with _sessions(request)() as session:
        enabled = await is_on(session, settings.daily_traffic)
        if enabled:
            rows = await daily_traffic(session, days=int(days), now=now)
            servers = list(
                await session.scalars(
                    select(VPNServer)
                    .where(VPNServer.id.in_({row.server_id for row in rows}))
                    .order_by(VPNServer.display_name)
                )
            )
    apply_auth_response_headers(response)
    return DailyTrafficResponse(
        enabled=enabled,
        today=now.date(),
        servers=[TrafficServer(id=item.id, name=item.display_name) for item in servers],
        items=[
            TrafficDay(
                day=row.day,
                server_id=row.server_id,
                received_bytes=row.received_bytes,
                sent_bytes=row.sent_bytes,
            )
            for row in rows
        ],
    )
