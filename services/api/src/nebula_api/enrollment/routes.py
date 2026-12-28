"""The route a node with no identity uses to obtain one.

Public, and it has to be: a VPS being enrolled holds an enrollment token and
nothing else, so requiring authentication would make enrolment impossible.
The token in the body is the credential, exactly as the activation and
password-reset routes work.

What keeps that safe is the service behind it, not this layer. Every refusal
there is indistinguishable, tokens are single-use and short-lived, and the
certificate's contents come from the token rather than from the request.
"""

import asyncio
import logging
from typing import Annotated, cast
from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException, Request, Response, status

from nebula_api import dns_provider, dns_records, dns_tunnels, server_cdn
from nebula_api.agent_client.client import AgentClientBuilder
from nebula_api.app_state import service_from
from nebula_api.auth.admin_authorization import authorize_admin_mutation
from nebula_api.auth.http import apply_auth_response_headers
from nebula_api.cloudflare_token import current_token, request_token
from nebula_api.db.engine import SessionFactory
from nebula_api.enrollment.schemas import (
    EnrollNodeRequest,
    EnrollNodeResponse,
    JoinRecordRequest,
    JoinRecordResponse,
    MintEnrollmentTokenRequest,
    MintEnrollmentTokenResponse,
)
from nebula_api.enrollment.service import (
    EnrollmentRejected,
    EnrollmentService,
    JoinTicket,
    LabelInUse,
)
from nebula_api.models.types import AdminRole
from nebula_api.pki import PkiError, issuing_authority_pem, load_certificate_authority
from nebula_api.settings import Settings

router = APIRouter(prefix="/v1/nodes", tags=["nodes"])
admin_router = APIRouter(prefix="/v1/admin/nodes", tags=["admin-nodes"])
_LOGGER = logging.getLogger(__name__)
# Pushes of a joining server's DNS tunnels still running; held so the event
# loop does not drop them before they finish.
_PUSHES: set["asyncio.Task[bool]"] = set()

_GENERIC_DETAIL = "Enrollment was not accepted"


def get_service(request: Request) -> EnrollmentService:
    return service_from(
        request,
        "enrollment_service",
        EnrollmentService,
        "Node enrollment is temporarily unavailable",
    )


@router.post("/enroll", response_model=EnrollNodeResponse)
async def enroll_node(
    payload: EnrollNodeRequest,
    request: Request,
    service: Annotated[EnrollmentService, Depends(get_service)],
) -> EnrollNodeResponse:
    """Exchange an enrollment token for a signed node certificate."""

    settings = cast(Settings, request.app.state.settings)
    try:
        authority = load_certificate_authority(
            settings.resolved_node_ca_certificate_file, settings.resolved_node_ca_key_file
        )
    except PkiError:
        # The deployment cannot issue certificates at all. That is an
        # operator problem rather than a bad request, and saying so is more
        # useful than refusing this particular token.
        _LOGGER.exception("the node certificate authority could not be loaded")
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Node enrollment is temporarily unavailable",
        ) from None

    # What the node will trust for clients: the authority behind the control
    # plane's certificate -- its own CA, or the node CA on an installation
    # that has not rotated yet (docs/runbooks/agent-certificates.md).
    client_authority = issuing_authority_pem(
        settings.resolved_agent_client_cert_file,
        [settings.resolved_client_ca_certificate_file, settings.resolved_node_ca_certificate_file],
    )

    try:
        enrolled = await service.redeem(
            token=payload.token,
            csr_pem=payload.certificate_request.encode("ascii", errors="strict"),
            authority=authority,
            client_authority_pem=client_authority,
            public_host=payload.public_host,
            agent_host=payload.agent_host,
            agent_port=payload.agent_port,
            protocol_profiles=payload.protocol_profiles,
            wireguard_client_pool=payload.wireguard_client_pool,
            wireguard_gateway_address=payload.wireguard_gateway_address,
            country=payload.country,
        )
    except UnicodeEncodeError:
        # A certificate request is PEM, which is ASCII. Refused the same way
        # as every other bad token so the response says nothing new.
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST, detail=_GENERIC_DETAIL
        ) from None
    except EnrollmentRejected:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST, detail=_GENERIC_DETAIL
        ) from None

    address = payload.agent_host or (request.client.host if request.client else "")
    await _give_dns_tunnel(
        request, settings, enrolled.server_id, address, rebuilt=not enrolled.created
    )
    await _give_cdn_name(request, settings, enrolled.server_id)
    return EnrollNodeResponse(
        server_id=enrolled.server_id,
        label=enrolled.label,
        certificate=enrolled.certificate_pem,
        ca_certificate=enrolled.ca_certificate_pem,
    )


async def _give_cdn_name(request: Request, settings: Settings, server_id: UUID) -> None:
    """A joined server's own name at Cloudflare (server_cdn.py), where the
    deployment uses Cloudflare's CDN. Goes on after the answer: the server
    needs that first."""

    sessions = cast(SessionFactory | None, getattr(request.app.state, "dns_tunnel_sessions", None))
    agents = cast(AgentClientBuilder | None, getattr(request.app.state, "dns_tunnel_agents", None))
    if sessions is None or agents is None or not settings.cloudflare_names():
        return
    try:
        secret = await current_token(settings, sessions)
    except Exception:
        _LOGGER.exception("the new server's CDN route was not set up")
        return
    if secret is not None:
        task = asyncio.create_task(server_cdn.give(sessions, settings, secret, agents, server_id))
        _PUSHES.add(task)
        task.add_done_callback(_PUSHES.discard)


async def _give_dns_tunnel(
    request: Request, settings: Settings, server_id: UUID, address: str, *, rebuilt: bool = False
) -> None:
    """A new server's own DNS tunnel and, with a Cloudflare token, its two
    records. A rebuilt server keeps the tunnels it had (never given new ones:
    one may have been removed on purpose), and their records move to its new
    address. Never fails the enrollment: what is missing shows in the panel
    (Servers, DNS tunnel; Server health, DNS records) to be fixed there."""

    sessions = cast(SessionFactory | None, getattr(request.app.state, "dns_tunnel_sessions", None))
    if sessions is None:
        return
    try:
        if rebuilt:
            tunnels = [
                entry
                for entry in await dns_tunnels.list_tunnels(sessions)
                if entry.server_id == server_id
            ]
        else:
            tunnels = await dns_tunnels.give_default(sessions, settings, server_id)
        agents = cast(
            AgentClientBuilder | None, getattr(request.app.state, "dns_tunnel_agents", None)
        )
        if tunnels and agents is not None:
            task = asyncio.create_task(dns_tunnels.push_when_up(sessions, agents, server_id))
            _PUSHES.add(task)
            task.add_done_callback(_PUSHES.discard)
        secret = await current_token(settings, sessions)
        if not tunnels or secret is None or not dns_records.public_ip(address):
            return
        records = [
            record
            for tunnel in tunnels
            for name in tunnel.domains
            for record in dns_records.tunnel_records(name, address, tunnel.server_code)
        ]
        for result in await dns_provider.apply(secret, records):
            _LOGGER.info(
                "dns tunnel record for %s: %s %s (%s)",
                tunnels[0].server_code,
                result.record.type,
                result.record.name,
                result.detail,
            )
    except Exception:
        _LOGGER.exception("the new server's DNS tunnel was not set up")


def join_name(settings: Settings, ticket: JoinTicket) -> str | None:
    """The one name a token may ask for: a rebuilt server's own, or the
    label beside the API's name (api.vpn.example.org ->
    <label>.vpn.example.org)."""

    if ticket.public_host and dns_records.url_host(f"https://{ticket.public_host}"):
        return ticket.public_host.lower()
    host = dns_records.url_host(settings.api_public_url)
    if host is None or host.count(".") < 2:
        return None
    return f"{ticket.label.lower()}.{host.split('.', 1)[1]}"


@router.post("/dns-record", response_model=JoinRecordResponse)
async def make_join_record(
    payload: JoinRecordRequest,
    request: Request,
    service: Annotated[EnrollmentService, Depends(get_service)],
) -> JoinRecordResponse:
    """A joining server's own A record, made before it enrolls -- it needs
    the name for its certificate -- when the control plane has a Cloudflare
    token (docs/runbooks/dns-records.md).

    What a token holder can do here is narrow: only the token's own name,
    only to the address the request comes from, never a name another server
    has, and a new server never changes a record that points elsewhere (a
    rebuilt one may move its own name to its new address). The token is not
    used up; enrollment does that."""

    settings = cast(Settings, request.app.state.settings)
    secret = await request_token(request)
    if secret is None:
        raise HTTPException(status_code=status.HTTP_409_CONFLICT, detail="no_dns_provider")
    try:
        ticket = await service.redeemable(payload.token)
    except EnrollmentRejected:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST, detail=_GENERIC_DETAIL
        ) from None
    name = payload.name.strip().lower().rstrip(".")
    if name != join_name(settings, ticket):
        raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail="name_not_allowed")
    address = request.client.host if request.client else ""
    if not dns_records.public_ip(address):
        # Behind a proxy (NEBULA_INSTALL_PROXY) the address is the proxy's.
        raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail="address_not_public")
    if await service.name_taken(name, except_server=ticket.server_id):
        raise HTTPException(status_code=status.HTTP_409_CONFLICT, detail="name_in_use")
    (result,) = await dns_provider.apply(
        secret,
        [dns_records.Record(name, "A", address, "server")],
        create_only=ticket.server_id is None,
    )
    if result.change is None and result.detail != "already in place":
        raise HTTPException(status_code=status.HTTP_409_CONFLICT, detail=result.detail)
    _LOGGER.info(
        "dns record for joining server %s: %s -> %s (%s)",
        ticket.label,
        name,
        address,
        result.detail,
    )
    return JoinRecordResponse(name=name, value=address, change=result.change)


@admin_router.post("/enrollment-tokens", response_model=MintEnrollmentTokenResponse)
async def mint_enrollment_token(
    payload: MintEnrollmentTokenRequest,
    request: Request,
    response: Response,
    service: Annotated[EnrollmentService, Depends(get_service)],
) -> MintEnrollmentTokenResponse:
    """A one-time token to add a server, for the panel's "Add server"."""

    principal = await authorize_admin_mutation(
        request,
        allowed_roles=frozenset({AdminRole.OWNER, AdminRole.OPERATOR}),
        require_step_up=True,
    )
    try:
        minted = await service.mint(
            label=payload.label, admin_id=principal.admin_id, rebuild=payload.rebuild
        )
    except LookupError as error:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND, detail="No server has this name"
        ) from error
    except LabelInUse as error:
        raise HTTPException(
            status_code=status.HTTP_409_CONFLICT, detail="A server already has this name"
        ) from error
    apply_auth_response_headers(response)
    settings = cast(Settings, request.app.state.settings)
    dns_name = None
    if await request_token(request):
        # The name the new server can have made for it (dns-record); the
        # panel puts it in the join command.
        dns_name = join_name(settings, await service.redeemable(minted.token))
    return MintEnrollmentTokenResponse(
        token=minted.token,
        label=minted.label,
        expires_at=minted.expires_at,
        api_url=settings.api_public_url.rstrip("/"),
        dns_name=dns_name,
    )
