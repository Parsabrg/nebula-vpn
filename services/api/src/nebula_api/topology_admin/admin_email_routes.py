"""The admin email (install.sh's NEBULA_ADMIN_EMAIL), from Settings.

It is this deployment's contact: what Let's Encrypt writes to about every
server's certificate, and the installer's answer when it runs again. Saved
here on the deployment, then sent to every running server, whose root tells
certbot and keeps the answer (infrastructure/configure/apply-request.py), the
way protocol changes go. A server that is busy, unreachable or too old is
named in the answer; saving again sends it again.

Not changed here: the email administrators sign in with (their accounts'),
and where alerts go (Settings, Alerts).
"""

import re
from uuid import UUID

from fastapi import APIRouter, HTTPException, Request, Response, status
from pydantic import BaseModel, ConfigDict, Field
from sqlalchemy import select

from nebula_api.agent_client.client import (
    AgentClientError,
    AgentRejected,
    SetAdminEmailRequest,
)
from nebula_api.auth.admin_authorization import authorize_admin_mutation, require_admin_session
from nebula_api.auth.http import apply_auth_response_headers
from nebula_api.models.deployment import Deployment
from nebula_api.models.topology import VPNServer
from nebula_api.models.types import RUNNING_SERVER_STATES, AdminRole
from nebula_api.topology_admin.protocols_routes import _audit, _state

router = APIRouter(prefix="/v1/admin/admin-email", tags=["admin-email"])
_ROLES = frozenset({AdminRole.OWNER})
# What certbot and the installer take without quoting; the agent and root
# check the same.
EMAIL = re.compile(
    r"[A-Za-z0-9_][A-Za-z0-9._%+-]{0,63}@[A-Za-z0-9-]{1,63}(?:\.[A-Za-z0-9-]{1,63})+"
)


class AdminEmailView(BaseModel):
    # None: not recorded (an installation older than the deployment record).
    email: str | None


class AdminEmailChoice(BaseModel):
    model_config = ConfigDict(extra="forbid")

    email: str = Field(min_length=3, max_length=254)


class ServerOutcome(BaseModel):
    server_code: str
    # sent, busy (a change is still being made), unreachable, too_old, or
    # what the server refused.
    outcome: str


class AdminEmailSaved(BaseModel):
    servers: list[ServerOutcome]


@router.get("", response_model=AdminEmailView)
async def get_admin_email(request: Request, response: Response) -> AdminEmailView:
    await require_admin_session(request)
    sessions, _agents = _state(request)
    async with sessions() as session:
        deployment = await session.scalar(select(Deployment))
    apply_auth_response_headers(response)
    return AdminEmailView(email=deployment.admin_email if deployment else None)


@router.post("", response_model=AdminEmailSaved)
async def set_admin_email(
    choice: AdminEmailChoice, request: Request, response: Response
) -> AdminEmailSaved:
    """Step-up: certificate warnings would go to whoever is named."""

    principal = await authorize_admin_mutation(request, allowed_roles=_ROLES, require_step_up=True)
    email = choice.email.strip()
    if not EMAIL.fullmatch(email):
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_CONTENT, detail="admin_email_invalid"
        )
    sessions, agents = _state(request)
    async with sessions() as session:
        deployment = await session.scalar(select(Deployment))
        if deployment is None:
            raise HTTPException(status_code=status.HTTP_409_CONFLICT, detail="not_initialized")
        deployment.admin_email = email
        servers = list(
            await session.scalars(
                select(VPNServer)
                .where(VPNServer.state.in_(RUNNING_SERVER_STATES))
                .order_by(VPNServer.code)
            )
        )
        await session.commit()
    outcomes: list[ServerOutcome] = []
    sent: list[UUID] = []
    for server in servers:
        try:
            async with agents(server.agent_host, server.agent_port) as agent:
                await agent.set_admin_email(SetAdminEmailRequest(email=email))
            outcome = "sent"
            sent.append(server.id)
        except AgentRejected as error:
            outcome = {404: "too_old", 409: "busy"}.get(error.status_code, error.detail)
        except AgentClientError:
            outcome = "unreachable"
        outcomes.append(ServerOutcome(server_code=server.code, outcome=outcome))
    for server_id in sent:
        await _audit(sessions, principal.admin_id, server_id, "admin_email_changed")
    apply_auth_response_headers(response)
    return AdminEmailSaved(servers=outcomes)
