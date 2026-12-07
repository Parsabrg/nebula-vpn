"""Who may open the admin panel and the admin API (install.sh's
NEBULA_ADMIN_ALLOW), from the panel's Settings.

nginx on the first server enforces it, on the address it accepted the
connection from. The API sees that same address: the panel passes nginx's
X-Real-IP on as X-Forwarded-For, trusted from the panel's container only
(FORWARDED_ALLOW_IPS). A list that leaves out the address asking is refused,
so a change here cannot lock its own admin out; anyone locked out another
way reopens it on the server: sudo NEBULA_ADMIN_ALLOW=any ./install.sh
--configure.

The change goes the way protocol changes do (protocols_routes.py): the first
server's agent leaves it for root, which writes nginx's snippet, checks and
reloads nginx, and keeps the answer for the installer.
"""

from ipaddress import ip_address, ip_network

from fastapi import APIRouter, HTTPException, Request, Response, status
from pydantic import BaseModel, ConfigDict, Field
from sqlalchemy import select

from nebula_api.agent_client.client import AgentClient, SetAdminAllowRequest
from nebula_api.auth.admin_authorization import authorize_admin_mutation, require_admin_session
from nebula_api.auth.http import apply_auth_response_headers
from nebula_api.models.topology import VPNServer
from nebula_api.models.types import AdminRole
from nebula_api.topology_admin.protocols_routes import (
    LOCAL_AGENT_HOST,
    JobItem,
    Started,
    _ask,
    _audit,
    _read,
    _state,
)

router = APIRouter(prefix="/v1/admin/admin-allow", tags=["admin-allow"])
_ROLES = frozenset({AdminRole.OWNER})


class AdminAllowView(BaseModel):
    # "any", or addresses and ranges separated by commas.
    allow: str
    # The address this request came from, as nginx saw it (None if unknown).
    your_address: str | None
    job: JobItem | None


class AdminAllowChoice(BaseModel):
    model_config = ConfigDict(extra="forbid")

    allow: str = Field(min_length=1, max_length=2000)


def your_address(request: Request) -> str | None:
    if request.client is None:
        return None
    try:
        address = ip_address(request.client.host)
    except ValueError:
        return None
    mapped = getattr(address, "ipv4_mapped", None)
    return str(mapped or address)


def lockout(allow: str, address: str | None) -> str | None:
    """Why this list would lock the admin asking out, or None. Entries
    that are not addresses are left to the server to refuse."""

    if allow.strip() == "any":
        return None
    if address is None:
        return "your address is not known here, so only any can be saved"
    networks = []
    for part in allow.split(","):
        try:
            networks.append(ip_network(part.strip(), strict=False))
        except ValueError:
            continue
    if not any(ip_address(address) in network for network in networks):
        return f"your address {address} is not in the list; you would be locked out"
    return None


async def _first_server(request: Request) -> VPNServer:
    sessions, _agents = _state(request)
    async with sessions() as session:
        server = await session.scalar(
            select(VPNServer).where(VPNServer.agent_host == LOCAL_AGENT_HOST)
        )
    if server is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="no_first_server")
    return server


@router.get("", response_model=AdminAllowView)
async def get_admin_allow(request: Request, response: Response) -> AdminAllowView:
    await require_admin_session(request)
    sessions, agents = _state(request)
    server = await _first_server(request)
    state = await _read(sessions, agents, server)
    if state.admin_allow is None:
        raise HTTPException(status_code=status.HTTP_409_CONFLICT, detail="agent_too_old")
    job = state.job
    apply_auth_response_headers(response)
    return AdminAllowView(
        allow=state.admin_allow,
        your_address=your_address(request),
        job=JobItem(state=job.state, reason=job.reason) if job is not None else None,
    )


@router.post("", response_model=Started, status_code=status.HTTP_202_ACCEPTED)
async def set_admin_allow(
    choice: AdminAllowChoice, request: Request, response: Response
) -> Started:
    """Step-up. The agent and root check the list; here, that it keeps the
    admin asking in."""

    principal = await authorize_admin_mutation(request, allowed_roles=_ROLES, require_step_up=True)
    reason = lockout(choice.allow, your_address(request))
    if reason is not None:
        raise HTTPException(status_code=status.HTTP_409_CONFLICT, detail=reason)
    sessions, agents = _state(request)
    server = await _first_server(request)

    async def ask(agent: AgentClient) -> str:
        return await agent.set_admin_allow(SetAdminAllowRequest(allow=choice.allow))

    job = await _ask(agents, server, ask)
    await _audit(sessions, principal.admin_id, server.id, "admin_allow_changed")
    apply_auth_response_headers(response)
    return Started(job=job)
