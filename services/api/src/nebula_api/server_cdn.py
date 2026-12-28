"""A joined server's own name at Cloudflare: its backup route.

The first server's CDN name leads to the first server only (cdn.py). Each
joined server gets a name of its own, `cdn-<code>` one label under the zone
(Cloudflare's free certificate covers no deeper), when it joins or from its
Protocols page:

1. `prepare` picks the name and makes its record and rules at Cloudflare. They
   come first: the certificate's check for the name arrives through them.
2. `turn_on` hands the name to the server's agent, and root runs the installer
   with it: the name goes on the certificate and into nginx.
3. `check`, in the usage poll, asks for a page through Cloudflare. Only once
   the server itself answered there do apps get the route.

Apps released before this know nothing of it and keep the server's own
address, which stays the main one (`XrayClientResponse.cdn`).
"""

import asyncio
import logging
import re
import time
from collections.abc import Callable
from typing import cast
from uuid import UUID

import httpx
from fastapi import Request
from sqlalchemy import func, or_, select, update

from nebula_api import dns_provider, dns_records
from nebula_api.agent_client.client import (
    AgentClient,
    AgentClientBuilder,
    AgentClientError,
    AgentProtocols,
    SetProtocolsRequest,
)
from nebula_api.cdn import CDN_TRANSPORTS, CdnRoute, cdn_route_for
from nebula_api.db.engine import SessionFactory
from nebula_api.dns_provider import ProviderError
from nebula_api.models import VPNServer
from nebula_api.settings import Settings

_LOGGER = logging.getLogger(__name__)
# What the shared Cloudflare rule sends gRPC to on every joined server.
GRPC_PORT = 8447
Routes = Callable[[str], tuple[CdnRoute | None, CdnRoute | None]]
# When each name not yet answering was last asked, for the poll that runs
# every few seconds.
_ASKED: dict[str, float] = {}
_ASK_EVERY = 60.0


def name_for(code: str, public_host: str, zones: list[str]) -> str | None:
    """`cdn-<code>` right under the zone that holds the server's name."""

    host = public_host.lower()
    zone = max((z for z in zones if host == z or host.endswith("." + z)), key=len, default=None)
    label = re.sub(r"[^a-z0-9]+", "-", code.lower()).strip("-")[:59].strip("-")
    return f"cdn-{label}.{zone}" if zone and label else None


def leads_there(settings: Settings, code: str, agent_host: str) -> bool:
    """Whether the first server's CDN names lead to this server: those the
    administrator listed, or without a list the first server alone."""

    if settings.cdn_servers.strip():
        return settings.behind_cdn(code)
    return not dns_records.public_ip(agent_host)


async def routes(request: Request) -> Routes:
    """By server code: the route its answers are given through (cdn.py), and
    its own name's, listed beside its address. At most one is set."""

    settings = cast(Settings, request.app.state.settings)
    shared = cdn_route_for(request)
    sessions = cast(SessionFactory | None, getattr(request.app.state, "dns_tunnel_sessions", None))
    if sessions is None:
        return lambda code: (shared if settings.behind_cdn(code) else None, None)
    async with sessions() as session:
        rows = await session.execute(
            select(VPNServer.code, VPNServer.agent_host, VPNServer.cdn_host, VPNServer.cdn_ready)
        )
        found = rows.all()
    pairs = {
        code: (None, own_route(settings, name))
        if name and ready
        else (shared if leads_there(settings, code, agent_host) else None, None)
        for code, agent_host, name, ready in found
    }
    return lambda code: pairs.get(code, (None, None))


def own_route(settings: Settings, name: str) -> CdnRoute:
    return CdnRoute(
        name, CDN_TRANSPORTS, settings.cdn_ech.strip() or None, settings.route_order == "direct"
    )


async def prepare(
    sessions: SessionFactory, settings: Settings, secret: str, server_id: UUID
) -> str:
    """The server's name, with its record and rules at Cloudflare. A name that
    is taken, or points somewhere else already, is refused."""

    async with sessions() as session:
        server = await session.get(VPNServer, server_id)
        if server is None:
            raise ProviderError("no such server")
        address = server.agent_host
        if not dns_records.public_ip(address):
            raise ProviderError("only a joined server has a name of its own")
        had = server.cdn_host
        name = had or name_for(server.code, server.public_host, await dns_provider.zones(secret))
        if name is None:
            raise ProviderError("this server's name is in no zone of the Cloudflare account")
        ours = {
            dns_records.url_host(settings.admin_public_url),
            dns_records.url_host(settings.api_public_url),
            *settings.cdn_names(),
        }
        taken = await session.scalar(
            select(VPNServer.id).where(
                VPNServer.id != server_id,
                or_(func.lower(VPNServer.public_host) == name, VPNServer.cdn_host == name),
            )
        )
        if name in ours or taken is not None or name == server.public_host.lower():
            raise ProviderError(f"{name} is in use")
        code = server.code
        # Not handed out until it answers again: a rebuilt server's
        # certificate does not cover the name yet.
        server.cdn_ready = False
        await session.commit()
    (made,) = await dns_provider.apply(
        secret,
        [dns_records.Record(name, "A", address, "cdn", proxied=True, server_code=code)],
        create_only=had is None,
    )
    if made.change is None and made.detail != "already in place":
        raise ProviderError(made.detail)
    # Saved before the rules, which are made for every name saved.
    async with sessions() as session:
        await session.execute(
            update(VPNServer).where(VPNServer.id == server_id).values(cdn_host=name)
        )
        await session.commit()
    known = await dns_records.servers(sessions)
    failed = [r for r in await dns_provider.apply_cdn(secret, settings, known) if not r.ok]
    if failed:
        raise ProviderError(failed[0].detail)
    return name


async def turn_on(agent: AgentClient, state: AgentProtocols, name: str) -> str:
    """Asks the server to serve the name, everything else as it is: the job."""

    return await agent.set_protocols(
        SetProtocolsRequest(
            protocols={p.name: p.port for p in state.protocols if p.enabled},
            wg_port=state.wg_port,
            hop=state.hop,
            cdn_name=name,
        )
    )


def unfit(state: AgentProtocols) -> str | None:
    """Why this server cannot have the route now, or None."""

    if not state.takes_cdn_name:
        return "agent_too_old"
    if any(p.name == "grpc" and p.enabled and p.port != GRPC_PORT for p in state.protocols):
        return "grpc_port_moved"
    return None


async def turn_off(sessions: SessionFactory, server_id: UUID) -> None:
    """Apps stop getting the route; the record at Cloudflare stays."""

    async with sessions() as session:
        await session.execute(
            update(VPNServer)
            .where(VPNServer.id == server_id)
            .values(cdn_host=None, cdn_ready=False)
        )
        await session.commit()


async def give(
    sessions: SessionFactory,
    settings: Settings,
    secret: str,
    agents: AgentClientBuilder,
    server_id: UUID,
    *,
    tries: int = 40,
    every: float = 15.0,
) -> bool:
    """A joining server's route, asked for as soon as its agent answers. The
    installer that is still running there finishes first. Never raises: what
    is missing shows on the server's Protocols page, to be made there."""

    try:
        name = await prepare(sessions, settings, secret, server_id)
        async with sessions() as session:
            server = await session.get(VPNServer, server_id)
        assert server is not None  # noqa: S101 - prepare found it
        for attempt in range(tries):
            if attempt:
                await asyncio.sleep(every)
            try:
                async with agents(server.agent_host, server.agent_port) as agent:
                    state = await agent.protocols()
                    if state is None or (reason := unfit(state)):
                        _LOGGER.info("no CDN route on %s: %s", server.code, reason if state else "")
                        return False
                    await turn_on(agent, state, name)
                    return True
            except AgentClientError:
                continue
    except Exception:
        _LOGGER.exception("the new server's CDN route was not set up")
    return False


async def check(sessions: SessionFactory, server_code: str) -> None:
    """Marks a prepared route ready once the server answers through it."""

    async with sessions() as session:
        name = await session.scalar(
            select(VPNServer.cdn_host).where(
                VPNServer.code == server_code,
                VPNServer.cdn_host.is_not(None),
                VPNServer.cdn_ready.is_(False),
            )
        )
    if not name or time.monotonic() - _ASKED.get(name, -_ASK_EVERY) < _ASK_EVERY:
        return
    _ASKED[name] = time.monotonic()
    if not await answers(name):
        return
    async with sessions() as session:
        await session.execute(
            update(VPNServer)
            .where(VPNServer.code == server_code, VPNServer.cdn_host == name)
            .values(cdn_ready=True)
        )
        await session.commit()
    _LOGGER.info("the CDN route of %s works", server_code)


async def answers(name: str, transport: httpx.AsyncBaseTransport | None = None) -> bool:
    """Whether the server's nginx is what answers at the name. Its site says
    404 to everything but its own paths; Cloudflare says 52x when it cannot
    reach the server or its certificate does not cover the name."""

    try:
        async with httpx.AsyncClient(timeout=5, transport=transport) as client:
            return (await client.get(f"https://{name}/")).status_code == 404
    except httpx.HTTPError:
        return False
