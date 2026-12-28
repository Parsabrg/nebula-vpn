"""The deployment's DNS records in the admin panel: every one it needs,
whether the public DNS has it right (dns_records.py), and -- with a
Cloudflare token -- making the missing ones (dns_provider.py)."""

from typing import cast

from fastapi import APIRouter, HTTPException, Request, Response, status
from pydantic import BaseModel

from nebula_api.auth.admin_authorization import authorize_admin_mutation, require_admin_session
from nebula_api.auth.http import apply_auth_response_headers
from nebula_api.cloudflare_token import current_token
from nebula_api.db.engine import SessionFactory
from nebula_api.dns_provider import apply, apply_cdn, audit, audit_cdn
from nebula_api.dns_records import Status, check, needed, servers
from nebula_api.dns_tunnels import list_tunnels
from nebula_api.models.types import AdminRole
from nebula_api.settings import Settings

router = APIRouter(prefix="/v1/admin/dns-records", tags=["admin-dns-records"])
_MUTATION_ROLES = frozenset({AdminRole.OWNER, AdminRole.OPERATOR})


class RecordStatusItem(BaseModel):
    name: str
    type: str
    value: str
    purpose: str
    proxied: bool
    ok: bool
    found: list[str]
    detail: str


class RecordsResponse(BaseModel):
    # "cloudflare" when the control plane can make the records itself.
    provider: str | None
    items: list[RecordStatusItem]


class AppliedItem(BaseModel):
    name: str
    type: str
    change: str | None
    detail: str
    # False when Cloudflare refused it, or it could not be done.
    ok: bool


class ApplyResponse(RecordsResponse):
    applied: list[AppliedItem]


def _context(request: Request) -> tuple[SessionFactory, Settings]:
    sessions = getattr(request.app.state, "dns_tunnel_sessions", None)
    if sessions is None:
        raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE)
    return cast(SessionFactory, sessions), cast(Settings, request.app.state.settings)


def _items(statuses: list[Status]) -> list[RecordStatusItem]:
    return [
        RecordStatusItem(
            name=s.record.name,
            type=s.record.type,
            value=s.record.value,
            purpose=s.record.purpose,
            proxied=s.record.proxied,
            ok=s.ok,
            found=s.found,
            detail=s.detail,
        )
        for s in statuses
    ]


@router.get("", response_model=RecordsResponse)
async def list_dns_records(request: Request, response: Response) -> RecordsResponse:
    """Looked up live, one name at a time: a few seconds."""

    await require_admin_session(request)
    sessions, settings = _context(request)
    statuses = await check(needed(settings, await servers(sessions), await list_tunnels(sessions)))
    apply_auth_response_headers(response)
    return RecordsResponse(
        provider="cloudflare" if await current_token(settings, sessions) else None,
        items=_items(statuses),
    )


@router.post("/apply", response_model=ApplyResponse)
async def apply_dns_records(request: Request, response: Response) -> ApplyResponse:
    """Creates or corrects, at Cloudflare, each record that needs fixing, and
    sets up each CDN name's rules there (which the public DNS cannot show).

    Step-up: it points the deployment's names somewhere."""

    principal = await authorize_admin_mutation(
        request, allowed_roles=_MUTATION_ROLES, require_step_up=True
    )
    sessions, settings = _context(request)
    secret = await current_token(settings, sessions)
    if secret is None:
        raise HTTPException(status_code=status.HTTP_409_CONFLICT, detail="no_dns_provider")
    known = await servers(sessions)
    tunnels = await list_tunnels(sessions)
    before = await check(needed(settings, known, tunnels))
    applied = await apply(secret, [s.record for s in before if not s.ok])
    await audit(sessions, applied, known, admin_id=principal.admin_id)
    # The CDN names' rules and zone settings, which the public DNS cannot
    # show: made every time, each reported whether it changed or not.
    cdn = await apply_cdn(secret, settings, known)
    await audit_cdn(sessions, cdn, known, admin_id=principal.admin_id)
    after = await check(needed(settings, known, tunnels))
    apply_auth_response_headers(response)
    return ApplyResponse(
        provider="cloudflare",
        items=_items(after),
        applied=[
            AppliedItem(
                name=a.record.name,
                type=a.record.type,
                change=a.change,
                detail=a.detail,
                ok=a.change is not None or a.detail == "already in place",
            )
            for a in applied
        ]
        + [
            AppliedItem(name=c.name, type=c.what, change=c.change, detail=c.detail, ok=c.ok)
            for c in cdn
        ],
    )
