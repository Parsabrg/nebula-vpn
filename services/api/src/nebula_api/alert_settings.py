"""Alerts from the admin panel: where they go and the traffic limit.

Every server's health check looks for doors a stranger could use and for
traffic nobody accounts for (nebula_agent.security_check); the first server's
check mails what it finds and what the control plane collects from the
others (server_problems.py). Saved here, these replace the installer's
NEBULA_ALERT_EMAIL and NEBULA_ALERT_TRAFFIC_GB_PER_DAY: the first server's
check reads them with `nebula-api alert-settings`, and the traffic limit
reaches every other server with the control plane's next question.
"""

import json
import re
from typing import cast
from uuid import uuid4

from fastapi import APIRouter, HTTPException, Request, Response, status
from pydantic import BaseModel, ConfigDict, Field
from sqlalchemy import select

from nebula_api.auth.admin_authorization import authorize_admin_mutation, require_admin_session
from nebula_api.auth.http import apply_auth_response_headers
from nebula_api.db.engine import SessionFactory, create_session_factory
from nebula_api.mail_settings import decrypt_secret, load_key
from nebula_api.models.operations import MailSettings
from nebula_api.models.topology import DeploymentChoice
from nebula_api.models.types import AdminRole
from nebula_api.settings import Settings
from nebula_api.topology_admin.service import TopologyAdminService

ALERT_EMAIL = "alert_email"
TRAFFIC = "alert_traffic_gb_per_day"
_ADDRESS = re.compile(r"^[^@\s,;<>]+@[^@\s,;<>.]+(?:\.[^@\s,;<>.]+)+$")

router = APIRouter(prefix="/v1/admin/alerts", tags=["admin-alerts"])
_ROLES = frozenset({AdminRole.OWNER})


class AlertChoice(BaseModel):
    model_config = ConfigDict(extra="forbid")

    # An address, or "off" for checks without email.
    alert_email: str = Field(min_length=2, max_length=320)
    # GB a day in and out of one server; 0 turns the traffic alert off.
    traffic_gb_per_day: int = Field(ge=0, le=1_000_000)


class AlertView(BaseModel):
    # None: the installer's value is in use (not known here).
    alert_email: str | None
    traffic_gb_per_day: int | None


async def saved(factory: SessionFactory) -> AlertView:
    async with factory() as session:
        rows: dict[str, str] = dict(
            (
                await session.execute(
                    select(DeploymentChoice.key, DeploymentChoice.value).where(
                        DeploymentChoice.key.in_((ALERT_EMAIL, TRAFFIC))
                    )
                )
            ).all()
        )
    traffic = rows.get(TRAFFIC)
    return AlertView(
        alert_email=rows.get(ALERT_EMAIL),
        traffic_gb_per_day=int(traffic) if traffic is not None else None,
    )


def _factory(request: Request) -> SessionFactory:
    engine = getattr(request.app.state, "database_engine", None)
    if engine is None:
        raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE)
    return create_session_factory(engine)


@router.get("", response_model=AlertView)
async def get_alerts(request: Request, response: Response) -> AlertView:
    await require_admin_session(request)
    apply_auth_response_headers(response)
    return await saved(_factory(request))


@router.post("", status_code=status.HTTP_204_NO_CONTENT)
async def set_alerts(choice: AlertChoice, request: Request, response: Response) -> Response:
    """Step-up: turning alerts off or sending them elsewhere hides problems."""

    principal = await authorize_admin_mutation(request, allowed_roles=_ROLES, require_step_up=True)
    email = choice.alert_email.strip()
    if email.lower() == "off":
        email = "off"
    elif not _ADDRESS.match(email):
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_CONTENT, detail="alert_email_invalid"
        )
    service = cast(
        TopologyAdminService | None, getattr(request.app.state, "topology_admin_service", None)
    )
    if service is None:
        raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE)
    for key, value in ((ALERT_EMAIL, email), (TRAFFIC, str(choice.traffic_gb_per_day))):
        await service.choose(key=key, value=value, admin_id=principal.admin_id, request_id=uuid4())
    apply_auth_response_headers(response)
    return Response(status_code=status.HTTP_204_NO_CONTENT, headers=dict(response.headers))


async def for_health_check(settings: Settings, factory: SessionFactory) -> str:
    """JSON for the first server's health check: the saved alert settings and,
    when email is set up in the panel, how to send it (its password or key
    decrypted). Printed only to root on this server through `docker exec`,
    which can read the key file anyway."""

    view = await saved(factory)
    mail: dict[str, object] | None = None
    async with factory() as session:
        row = await session.scalar(select(MailSettings))
    if row is not None:
        secret = ""
        if row.secret:
            key = load_key(settings)
            if key is None:
                raise ValueError("no settings key to open the saved email password")
            secret = decrypt_secret(key, row.secret)
        mail = {
            "provider": row.provider,
            "sender": row.email_from,
            "smtp_host": row.smtp_host,
            "smtp_port": row.smtp_port,
            "smtp_username": row.smtp_username,
            "smtp_security": row.smtp_security,
            "secret": secret,
        }
    return json.dumps(
        {
            "alert_email": view.alert_email,
            "traffic_gb_per_day": view.traffic_gb_per_day,
            "mail": mail,
        }
    )
