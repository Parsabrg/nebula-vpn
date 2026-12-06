"""Each server's protocols, their ports and Hysteria2's hop range, from the
admin panel: what install.sh --configure asks, changed without SSH.

The server's agent writes the change for root, which runs the installer with
it (infrastructure/configure/apply-request.py) and reports back. Reading a
finished change here acts on it -- the profiles turned on and off are
offered or withdrawn, as the installer does for the first server itself --
and acknowledges it, so it is acted on once.

Not changed here: XHTTP's port (nginx's site is written again on every
installer run), the first server's gRPC port (the CDN route's), and the
port of a protocol a relay forwards (relays forward to the usual port;
Hysteria2 always answers there too).
"""

import logging
from typing import cast
from uuid import UUID, uuid4

from fastapi import APIRouter, HTTPException, Request, Response, status
from pydantic import BaseModel, ConfigDict, Field
from sqlalchemy import select

from nebula_api.agent_client.client import (
    AgentClientBuilder,
    AgentClientError,
    AgentProtocols,
    AgentRejected,
    SetProtocolsRequest,
)
from nebula_api.auth.admin_authorization import authorize_admin_mutation, require_admin_session
from nebula_api.auth.audit import add_audit_event
from nebula_api.auth.http import apply_auth_response_headers
from nebula_api.db.engine import SessionFactory
from nebula_api.models.topology import VPNServer
from nebula_api.models.types import AdminRole
from nebula_api.relays import relay_list
from nebula_api.topology_seed import disable_server_capability, enable_server_capability

_LOGGER = logging.getLogger(__name__)

router = APIRouter(prefix="/v1/admin/vpn-servers", tags=["admin-protocols"])
# Owners only: it opens and closes ports on the server.
_ROLES = frozenset({AdminRole.OWNER})
# The first server's agent, on the compose network (install.sh enrols it so).
LOCAL_AGENT_HOST = "172.30.101.1"
PROFILES = {
    "grpc": ("vless-grpc-tls",),
    "ws": ("vless-ws-tls",),
    "tcp": ("vless-tcp-tls",),
    "hysteria": ("hysteria2",),
    "ss2022": ("shadowsocks-2022",),
    "vlessenc": ("vless-enc",),
    "vmess": ("vmess-raw", "vmess-ws"),
    "reality": ("vless-reality-vision", "vless-reality-xhttp"),
}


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


class ProtocolsChoice(BaseModel):
    model_config = ConfigDict(extra="forbid")

    protocols: dict[str, int] = Field(max_length=len(PROFILES))
    wg_port: int = Field(ge=1, le=65_535)
    hop: str = Field(pattern=r"^(|[0-9]{4,5}-[0-9]{4,5})$")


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


async def act_on(sessions: SessionFactory, server_code: str, state: AgentProtocols) -> None:
    """Offer and withdraw what a finished change turned on and off."""

    job = state.job
    if job is None or job.state != "done":
        return
    for code in job.enabled:
        for each in (code, f"{code}-adblock"):
            try:
                await enable_server_capability(
                    sessions, server_code=server_code, protocol_profile_code=each
                )
            except ValueError:
                _LOGGER.info("no profile %s to offer on %s", each, server_code)
    for code in job.disabled:
        for each in (code, f"{code}-adblock"):
            await disable_server_capability(
                sessions, server_code=server_code, protocol_profile_code=each
            )


async def _read(agents: AgentClientBuilder, server: VPNServer) -> AgentProtocols:
    try:
        async with agents(server.agent_host, server.agent_port) as agent:
            state = await agent.protocols()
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
    state = await _read(agents, server)
    job = state.job
    if job is not None and job.state in ("done", "failed") and job.job:
        await act_on(sessions, server.code, state)
        try:
            async with agents(server.agent_host, server.agent_port) as agent:
                await agent.ack_protocols(job.job)
        except AgentClientError:
            pass  # Acted on again next time: enabling and disabling repeat safely.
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
    )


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
    state = await _read(agents, server)
    now = {p.name: p.port for p in state.protocols}
    for name, why in (await fixed_ports(request, server)).items():
        if name in choice.protocols and choice.protocols[name] != now.get(name):
            raise HTTPException(
                status_code=status.HTTP_409_CONFLICT,
                detail=f"{name}: its port stays {now.get(name)}, {why}",
            )
    try:
        async with agents(server.agent_host, server.agent_port) as agent:
            job = await agent.set_protocols(
                SetProtocolsRequest(
                    protocols=choice.protocols, wg_port=choice.wg_port, hop=choice.hop
                )
            )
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
    async with sessions() as session:
        add_audit_event(
            session,
            actor_kind="admin",
            actor_id=principal.admin_id,
            target_kind="vpn_server",
            target_id=server.id,
            event_code="setting_changed",
            outcome="succeeded",
            request_id=uuid4(),
            reason_code="protocols_changed",
        )
        await session.commit()
    apply_auth_response_headers(response)
    return Started(job=job)
