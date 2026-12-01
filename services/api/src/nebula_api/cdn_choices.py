"""The CDN routes, chosen in the admin panel; see nebula_api.cdn for what they do.

compose.env gives the defaults (NEBULA_CDN_HOST, NEBULA_OTHER_CDN_HOSTS,
NEBULA_FRONT_HOSTS, NEBULA_CDN_ECH, NEBULA_CDN_SERVERS); a value saved here replaces its
default, an empty one included ("none"). Nothing about any one provider is
built in: Cloudflare can be set up with its API (dns_provider.apply_cdn),
any other CDN or web host by the operator, with the origin this page shows.

The API is one process, so the saved values are applied to
`app.state.settings` at startup and on every save; the CLI applies them with
`with_saved` before it reads a CDN setting.
"""

import asyncio
import base64
import binascii
import logging
import re
from collections.abc import Iterable
from typing import Any, cast
from uuid import UUID, uuid4

from fastapi import APIRouter, HTTPException, Request, Response, status
from pydantic import BaseModel, ConfigDict, Field
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncEngine

from nebula_api.auth.admin_authorization import authorize_admin_mutation, require_admin_session
from nebula_api.auth.audit import add_audit_event
from nebula_api.auth.http import apply_auth_response_headers
from nebula_api.db.engine import SessionFactory, create_session_factory
from nebula_api.dns_records import ServerAddress, public_ip, servers
from nebula_api.models.topology import DeploymentChoice
from nebula_api.models.types import AdminRole
from nebula_api.settings import Settings

_LOGGER = logging.getLogger(__name__)
# Saved key -> the Settings field it replaces.
FIELDS = {
    "cdn_hosts": "cdn_host",
    "other_cdn_hosts": "other_cdn_hosts",
    "front_hosts": "front_hosts",
    "cdn_ech": "cdn_ech",
    "cdn_servers": "cdn_servers",
}
_HOST = re.compile(r"^(?=.{1,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$")


def _split(value: str) -> list[str]:
    return [part.strip() for part in value.split(",") if part.strip()]


async def saved(session_factory: SessionFactory) -> dict[str, str]:
    """The saved CDN values by Settings field; fields never saved are absent."""

    async with session_factory() as session:
        rows = await session.execute(
            select(DeploymentChoice.key, DeploymentChoice.value).where(
                DeploymentChoice.key.in_(FIELDS)
            )
        )
        return {FIELDS[key]: value for key, value in rows.all()}


async def with_saved(settings: Settings, session_factory: SessionFactory) -> Settings:
    """[settings] with the saved CDN values in place of compose.env's."""

    return settings.model_copy(update=await saved(session_factory))


async def load_saved(
    app: Any, base: Settings, session_factory: SessionFactory, retry_seconds: float = 10
) -> None:
    """Put the saved CDN values on `app.state.settings`, retrying until the
    database answers: an API started before it keeps compose.env's values
    meanwhile instead of failing to start."""

    while True:
        try:
            app.state.settings = await with_saved(base, session_factory)
            return
        except Exception:
            _LOGGER.warning("CDN choices not loaded yet; retrying", exc_info=True)
            await asyncio.sleep(retry_seconds)


def hosts(values: Iterable[str], what: str) -> str:
    """Comma-joined, lower-case names, each a plain DNS name, no repeats."""

    clean: list[str] = []
    for value in values:
        name = value.strip().lower().rstrip(".")
        if not name:
            continue
        if not _HOST.fullmatch(name):
            raise ValueError(f"{what}: '{value}' is not a domain name")
        if name not in clean:
            clean.append(name)
    return ",".join(clean)


_ECH_LOOKUP = re.compile(
    r"^(?=.{1,400}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}"
    r"\+(udp|tcp|https|h2c|quic)://[A-Za-z0-9.:/_-]+$"
)


def ech(value: str) -> str:
    """Xray's echConfigList: a name and the DNS server to look its key up
    through (`cloudflare-ech.com+udp://1.1.1.1`), or the key list itself in
    base64."""

    value = "".join(value.split())
    if not value or _ECH_LOOKUP.fullmatch(value):
        return value
    try:
        decoded = base64.b64decode(value, validate=True)
    except binascii.Error:
        decoded = b""
    if len(decoded) < 8 or len(value) > 4000:
        raise ValueError(
            "ECH: neither name+DNS server (cloudflare-ech.com+udp://1.1.1.1) nor a base64 key list"
        )
    return value


def origin(settings: Settings, servers: Iterable[ServerAddress]) -> str | None:
    """Where a CDN or web host sends requests on this server: the control
    plane's TLS site, which serves the XHTTP path and the API (/v1/). None
    before it has a server."""

    local = next((s for s in servers if not public_ip(s.agent_host)), None)
    if local is None or not local.public_host:
        return None
    return f"https://{local.public_host}:{settings.cdn_origin_port}"


router = APIRouter(prefix="/v1/admin/cdn", tags=["admin-cdn"])


class CdnChoices(BaseModel):
    model_config = ConfigDict(extra="forbid")

    # Cloudflare-proxied names: Cloudflare's ECH, DNS record and rules apply.
    cdn_hosts: list[str] = Field(default_factory=list, max_length=20)
    # Any other CDN's names.
    other_cdn_hosts: list[str] = Field(default_factory=list, max_length=20)
    front_hosts: list[str] = Field(default_factory=list, max_length=20)
    cdn_ech: str = Field(default="", max_length=4000)
    # Codes of the servers a CDN name reaches; empty: every server.
    cdn_servers: list[str] = Field(default_factory=list, max_length=100)


class CdnView(CdnChoices):
    model_config = ConfigDict(extra="forbid")

    # Each field: "saved" in the panel, or "environment" (compose.env).
    sources: dict[str, str]
    origin: str | None
    xhttp_path: str
    server_codes: list[str]


def _session_factory(request: Request) -> SessionFactory:
    engine = getattr(request.app.state, "database_engine", None)
    if engine is None:
        raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE)
    return create_session_factory(cast(AsyncEngine, engine))


@router.get("", response_model=CdnView)
async def get_cdn(request: Request, response: Response) -> CdnView:
    await require_admin_session(request)
    factory = _session_factory(request)
    stored = await saved(factory)
    known = await servers(factory)
    settings: Settings = request.app.state.settings
    apply_auth_response_headers(response)
    return CdnView(
        cdn_hosts=_split(settings.cdn_host),
        other_cdn_hosts=_split(settings.other_cdn_hosts),
        front_hosts=_split(settings.front_hosts),
        cdn_ech=settings.cdn_ech.strip(),
        cdn_servers=_split(settings.cdn_servers),
        sources={
            key: "saved" if field in stored else "environment" for key, field in FIELDS.items()
        },
        origin=origin(settings, known),
        xhttp_path=settings.xray_xhttp_path,
        server_codes=[server.code for server in known],
    )


def validate(payload: CdnChoices, known_servers: set[str]) -> dict[str, str]:
    """The values to save, by key; ValueError says what is wrong."""

    values = {
        "cdn_hosts": hosts(payload.cdn_hosts, "Cloudflare"),
        "other_cdn_hosts": hosts(payload.other_cdn_hosts, "CDN"),
        "front_hosts": hosts(payload.front_hosts, "Web host"),
        "cdn_ech": ech(payload.cdn_ech),
        "cdn_servers": ",".join(dict.fromkeys(c.strip() for c in payload.cdn_servers if c.strip())),
    }
    unknown = [c for c in _split(values["cdn_servers"]) if c not in known_servers]
    if unknown:
        raise ValueError(f"Servers: no server with the code {', '.join(unknown)}")
    seen = [
        name
        for key in ("cdn_hosts", "other_cdn_hosts", "front_hosts")
        for name in _split(values[key])
    ]
    twice = sorted({name for name in seen if seen.count(name) > 1})
    if twice:
        raise ValueError(f"{', '.join(twice)}: a name goes in one list only")
    return values


async def save(session_factory: SessionFactory, values: dict[str, str], admin_id: UUID) -> None:
    """Store [values], one audit event per value that changed."""

    async with session_factory() as session, session.begin():
        rows = {
            row.key: row
            for row in await session.scalars(
                select(DeploymentChoice).where(DeploymentChoice.key.in_(FIELDS)).with_for_update()
            )
        }
        for key, value in values.items():
            row = rows.get(key)
            if row is None:
                row = DeploymentChoice(id=uuid4(), key=key, value=value)
                session.add(row)
            elif row.value == value:
                continue
            row.value = value
            row.updated_by_admin_id = admin_id
            await session.flush()
            add_audit_event(
                session,
                actor_kind="admin",
                actor_id=admin_id,
                target_kind="setting",
                target_id=row.id,
                event_code="setting_changed",
                outcome="succeeded",
                request_id=uuid4(),
                reason_code=key,
            )


@router.post("", status_code=status.HTTP_204_NO_CONTENT)
async def set_cdn(payload: CdnChoices, request: Request, response: Response) -> Response:
    principal = await authorize_admin_mutation(
        request, allowed_roles=frozenset({AdminRole.OWNER, AdminRole.OPERATOR})
    )
    factory = _session_factory(request)
    try:
        values = validate(payload, {server.code for server in await servers(factory)})
    except ValueError as error:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_CONTENT, detail=str(error)
        ) from None
    await save(factory, values, principal.admin_id)
    base: Settings = request.app.state.base_settings
    request.app.state.settings = await with_saved(base, factory)
    apply_auth_response_headers(response)
    return Response(status_code=status.HTTP_204_NO_CONTENT, headers=dict(response.headers))
