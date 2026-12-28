"""Each server's protocols, their ports and Hysteria2's hop range, from the
admin panel: what install.sh --configure asks, changed without SSH.

The server's agent writes the change for root, which runs the installer with
it (infrastructure/configure/apply-request.py) and reports back; a finished
change is acted on by protocol_changes.finish, here and in the usage poll.

Not changed here: XHTTP's port (nginx's site is written again on every
installer run), the first server's gRPC port (the CDN route's), and the
port of a protocol a relay forwards (relays forward to the usual port;
Hysteria2 always answers there too). Refused too: a port a relay on this
server forwards, and UDP 8450 for another protocol (it leads to Hysteria2).

A joined server's resolver upstreams (install.sh's NEBULA_DNS_UPSTREAMS) are
changed here too, the same way; the first server's resolver is the control
plane's own (infrastructure/adguard).
"""

from collections.abc import Awaitable, Callable
from typing import Literal, cast
from uuid import UUID, uuid4

import httpx
from fastapi import APIRouter, HTTPException, Request, Response, status
from pydantic import BaseModel, ConfigDict, Field
from sqlalchemy import select

from nebula_api import server_cdn
from nebula_api.agent_client.client import (
    AgentClient,
    AgentClientBuilder,
    AgentClientError,
    AgentProtocols,
    AgentRejected,
    SetDnsUpstreamsRequest,
    SetProtocolsRequest,
)
from nebula_api.auth.admin_authorization import authorize_admin_mutation, require_admin_session
from nebula_api.auth.audit import add_audit_event
from nebula_api.auth.http import apply_auth_response_headers
from nebula_api.cloudflare_token import request_token
from nebula_api.db.engine import SessionFactory
from nebula_api.dns_provider import ProviderError
from nebula_api.dns_records import public_ip
from nebula_api.models.topology import VPNServer
from nebula_api.models.types import AdminRole
from nebula_api.protocol_changes import PROFILES, finish
from nebula_api.relays import relay_list

router = APIRouter(prefix="/v1/admin/vpn-servers", tags=["admin-protocols"])
# Owners only: it opens and closes ports on the server.
_ROLES = frozenset({AdminRole.OWNER})
# The first server's agent, on the compose network (install.sh enrols it so).
LOCAL_AGENT_HOST = "172.30.101.1"
# VMess and REALITY take their port and the next one.
_WIDTH = {"vmess": 2, "reality": 2}


class ProtocolItem(BaseModel):
    name: str
    enabled: bool
    port: int
    # Why its port cannot be changed here, or None.
    port_fixed: str | None


class JobItem(BaseModel):
    state: str
    reason: str | None


class ProtocolsView(BaseModel):
    server_code: str
    protocols: list[ProtocolItem]
    xhttp_port: int
    wg_port: int
    hop: str
    # The change being made, or the one just finished (shown once).
    job: JobItem | None
    # A joined server's resolver upstreams; None on the first server.
    dns_upstreams: list[str] | None
    # Post-quantum key exchange in nginx (install.sh's NEBULA_TLS_PQ): the
    # setting, None on a server whose installer predates it, and whether it
    # is in use (auto needs OpenSSL 3.5+).
    tls_pq: Literal["auto", "on", "off"] | None
    tls_pq_active: bool
    # TCP congestion control (NEBULA_BBR), likewise.
    bbr: Literal["on", "off"] | None
    bbr_active: bool
    # A joined server's own CDN name (server_cdn.py): None on the first
    # server, whose names are on the CDN page.
    cdn: "CdnItem | None"


class CdnItem(BaseModel):
    host: str | None
    # Whether the server answers through it; apps get it only then.
    ready: bool
    # Why it cannot be turned on here, or None.
    problem: str | None


class CdnChoice(BaseModel):
    model_config = ConfigDict(extra="forbid")

    on: bool


class ProtocolsChoice(BaseModel):
    model_config = ConfigDict(extra="forbid")

    protocols: dict[str, int] = Field(max_length=len(PROFILES))
    wg_port: int = Field(ge=1, le=65_535)
    hop: str = Field(pattern=r"^(|[0-9]{4,5}-[0-9]{4,5})$")
    tls_pq: Literal["auto", "on", "off"] | None = None
    bbr: Literal["on", "off"] | None = None


class DnsChoice(BaseModel):
    model_config = ConfigDict(extra="forbid")

    # Checked on the server: by address, scheme://address[:port][/path].
    upstreams: list[str] = Field(min_length=1, max_length=8)


class Started(BaseModel):
    job: str


def _state(request: Request) -> tuple[SessionFactory, AgentClientBuilder]:
    # The same session factory and agent client the DNS tunnel routes use.
    sessions = getattr(request.app.state, "dns_tunnel_sessions", None)
    agents = getattr(request.app.state, "dns_tunnel_agents", None)
    if sessions is None or agents is None:
        raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE)
    return cast(SessionFactory, sessions), cast(AgentClientBuilder, agents)


async def _server(sessions: SessionFactory, server_id: UUID) -> VPNServer:
    async with sessions() as session:
        server = await session.scalar(select(VPNServer).where(VPNServer.id == server_id))
    if server is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Server not found")
    return server


async def fixed_ports(request: Request, server: VPNServer) -> dict[str, str]:
    """Protocols whose port is not changed here, and why."""

    fixed: dict[str, str] = {}
    if server.agent_host == LOCAL_AGENT_HOST:
        fixed["grpc"] = "the CDN route uses it"
    if server.cdn_host:
        fixed["grpc"] = "the CDN route uses it"
    relayed = {
        code
        for relay in await relay_list(request)
        if relay.exit == server.code
        for code in relay.ports
    }
    for name, codes in PROFILES.items():
        if name != "hysteria" and relayed & set(codes):
            fixed.setdefault(name, "a relay forwards it")
    return fixed


async def _read(
    sessions: SessionFactory, agents: AgentClientBuilder, server: VPNServer
) -> AgentProtocols:
    try:
        async with agents(server.agent_host, server.agent_port) as agent:
            state = await finish(sessions, agent, server.code)
    except AgentClientError as error:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE, detail="server_unreachable"
        ) from error
    if state is None:
        raise HTTPException(status_code=status.HTTP_409_CONFLICT, detail="agent_too_old")
    return state


@router.get("/{server_id}/protocols", response_model=ProtocolsView)
async def get_protocols(server_id: UUID, request: Request, response: Response) -> ProtocolsView:
    await require_admin_session(request)
    sessions, agents = _state(request)
    server = await _server(sessions, server_id)
    state = await _read(sessions, agents, server)
    job = state.job
    fixed = await fixed_ports(request, server)
    apply_auth_response_headers(response)
    return ProtocolsView(
        server_code=server.code,
        protocols=[
            ProtocolItem(name=p.name, enabled=p.enabled, port=p.port, port_fixed=fixed.get(p.name))
            for p in state.protocols
            if p.name in PROFILES
        ],
        xhttp_port=state.xhttp_port,
        wg_port=state.wg_port,
        hop=state.hop,
        job=JobItem(state=job.state, reason=job.reason) if job is not None else None,
        dns_upstreams=state.dns_upstreams,
        tls_pq=state.tls_pq,
        tls_pq_active=state.tls_pq_active,
        bbr=state.bbr,
        bbr_active=state.bbr_active,
        cdn=CdnItem(
            host=server.cdn_host,
            ready=server.cdn_ready,
            problem=server_cdn.unfit(state)
            or (None if await request_token(request) else "no_dns_provider"),
        )
        if public_ip(server.agent_host)
        else None,
    )


@router.post("/{server_id}/cdn", response_model=Started, status_code=status.HTTP_202_ACCEPTED)
async def set_cdn(
    server_id: UUID, choice: CdnChoice, request: Request, response: Response
) -> Started:
    """Step-up. On: the server's own name at Cloudflare, then the server told
    to serve it (server_cdn.py). Off: apps stop getting it, at once."""

    principal = await authorize_admin_mutation(request, allowed_roles=_ROLES, require_step_up=True)
    sessions, agents = _state(request)
    server = await _server(sessions, server_id)
    if not choice.on:
        await server_cdn.turn_off(sessions, server_id)
        await _audit(sessions, principal.admin_id, server.id, "cdn_name_off")
        apply_auth_response_headers(response)
        return Started(job="")
    secret = await request_token(request)
    if secret is None:
        raise HTTPException(status_code=status.HTTP_409_CONFLICT, detail="no_dns_provider")
    state = await _read(sessions, agents, server)
    if reason := server_cdn.unfit(state):
        raise HTTPException(status_code=status.HTTP_409_CONFLICT, detail=reason)
    if state.job is not None and state.job.state in ("pending", "running"):
        raise HTTPException(
            status_code=status.HTTP_409_CONFLICT, detail="a change is still being made"
        )
    try:
        name = await server_cdn.prepare(sessions, request.app.state.settings, secret, server_id)
    except (ProviderError, httpx.HTTPError) as error:
        raise HTTPException(
            status_code=status.HTTP_409_CONFLICT, detail=str(error) or "cloudflare_unreachable"
        ) from error
    job = await _ask(agents, server, lambda agent: server_cdn.turn_on(agent, state, name))
    await _audit(sessions, principal.admin_id, server.id, "cdn_name_on")
    apply_auth_response_headers(response)
    return Started(job=job)


@router.post("/{server_id}/protocols", response_model=Started, status_code=status.HTTP_202_ACCEPTED)
async def set_protocols(
    server_id: UUID, choice: ProtocolsChoice, request: Request, response: Response
) -> Started:
    """Step-up. The agent checks the ports against what listens there; root
    checks it all again before the installer runs."""

    unknown = set(choice.protocols) - set(PROFILES)
    if unknown:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_CONTENT,
            detail=f"unknown protocol {sorted(unknown)[0]}",
        )
    principal = await authorize_admin_mutation(request, allowed_roles=_ROLES, require_step_up=True)
    sessions, agents = _state(request)
    server = await _server(sessions, server_id)
    state = await _read(sessions, agents, server)
    now = {p.name: p.port for p in state.protocols}
    # Redirected, not listened on: the agent cannot see these as taken.
    forwarded = {
        port
        for relay in await relay_list(request)
        if relay.via == server.code
        for port in relay.ports.values()
    }
    for name, port in choice.protocols.items():
        mine = {port + i for i in range(_WIDTH.get(name, 1))}
        if mine & forwarded:
            raise HTTPException(
                status_code=status.HTTP_409_CONFLICT,
                detail=f"{name}: port {min(mine & forwarded)} is a relay's on this server",
            )
    if choice.protocols.get("ss2022") == 8450:
        raise HTTPException(
            status_code=status.HTTP_409_CONFLICT,
            detail="ss2022: UDP 8450 is Hysteria2's on every server",
        )
    for name, why in (await fixed_ports(request, server)).items():
        if name in choice.protocols and choice.protocols[name] != now.get(name):
            raise HTTPException(
                status_code=status.HTTP_409_CONFLICT,
                detail=f"{name}: its port stays {now.get(name)}, {why}",
            )

    async def ask(agent: AgentClient) -> str:
        return await agent.set_protocols(
            SetProtocolsRequest(
                protocols=choice.protocols,
                wg_port=choice.wg_port,
                hop=choice.hop,
                tls_pq=choice.tls_pq,
                bbr=choice.bbr,
            )
        )

    job = await _ask(agents, server, ask)
    await _audit(sessions, principal.admin_id, server.id, "protocols_changed")
    apply_auth_response_headers(response)
    return Started(job=job)


@router.post(
    "/{server_id}/dns-upstreams", response_model=Started, status_code=status.HTTP_202_ACCEPTED
)
async def set_dns_upstreams(
    server_id: UUID, choice: DnsChoice, request: Request, response: Response
) -> Started:
    """Step-up. The agent and root check each upstream; root restarts the
    resolver with them and puts the old ones back if it does not start."""

    principal = await authorize_admin_mutation(request, allowed_roles=_ROLES, require_step_up=True)
    sessions, agents = _state(request)
    server = await _server(sessions, server_id)

    async def ask(agent: AgentClient) -> str:
        return await agent.set_dns_upstreams(SetDnsUpstreamsRequest(upstreams=choice.upstreams))

    job = await _ask(agents, server, ask)
    await _audit(sessions, principal.admin_id, server.id, "dns_upstreams_changed")
    apply_auth_response_headers(response)
    return Started(job=job)


async def _ask(
    agents: AgentClientBuilder, server: VPNServer, ask: Callable[[AgentClient], Awaitable[str]]
) -> str:
    try:
        async with agents(server.agent_host, server.agent_port) as agent:
            return await ask(agent)
    except AgentRejected as error:
        raise HTTPException(
            status_code=error.status_code
            if error.status_code in (409, 422)
            else status.HTTP_502_BAD_GATEWAY,
            detail=error.detail,
        ) from error
    except AgentClientError as error:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE, detail="server_unreachable"
        ) from error


async def _audit(sessions: SessionFactory, admin_id: UUID, server_id: UUID, reason: str) -> None:
    async with sessions() as session:
        add_audit_event(
            session,
            actor_kind="admin",
            actor_id=admin_id,
            target_kind="vpn_server",
            target_id=server_id,
            event_code="setting_changed",
            outcome="succeeded",
            request_id=uuid4(),
            reason_code=reason,
        )
        await session.commit()
