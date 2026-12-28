"""User-facing, session-gated server/profile discovery route."""

from typing import Annotated

from fastapi import APIRouter, Depends, Request, Response

from nebula_api import server_cdn
from nebula_api.app_state import service_from
from nebula_api.auth.http import apply_auth_response_headers
from nebula_api.auth.user_authorization import require_user_session
from nebula_api.auth.user_service import AuthenticatedUser
from nebula_api.cdn import CDN_PORT
from nebula_api.relays import relay_list, relays_up, with_relays
from nebula_api.servers.schemas import (
    AvailableProfileItem,
    AvailableServerItem,
    AvailableServerListResponse,
)
from nebula_api.servers.service import ServerDiscoveryService

router = APIRouter(prefix="/v1/servers", tags=["servers"])


def _service(request: Request) -> ServerDiscoveryService:
    return service_from(
        request,
        "server_discovery_service",
        ServerDiscoveryService,
        "Server discovery is temporarily unavailable",
    )


@router.get("/", response_model=AvailableServerListResponse)
async def list_available_servers(
    request: Request,
    response: Response,
    principal: Annotated[AuthenticatedUser, Depends(require_user_session)],
    include_maintenance: bool = False,
) -> AvailableServerListResponse:
    entries = await _service(request).list_available_servers(
        principal.user_id, include_maintenance=include_maintenance
    )
    relays = await relay_list(request)
    if relays:
        entries = with_relays(
            entries,
            relays,
            await relays_up(request, relays),
            include_maintenance=include_maintenance,
            countries=await _service(request).countries(),
        )
    # Every profile is listed on every route. Through the CDN, the ones that
    # cross it are listed at the CDN's port; the rest keep their own and will
    # simply not answer from a network that blocks this server's address --
    # which the app's per-protocol test shows, rather than hiding them. A
    # profile that fails here can work from another network, or on another
    # deployment of this server whose address is not blocked.
    # Only for the servers the CDN reaches, as when a credential is issued
    # (provisioning/client_credentials.py): the app fetches a credential again
    # when its port is not the listed one.
    # A server with a CDN name of its own is listed at its own address.
    routes = await server_cdn.routes(request)
    apply_auth_response_headers(response)
    return AvailableServerListResponse(
        items=[
            AvailableServerItem(
                code=entry.code,
                display_name=entry.display_name,
                public_host=entry.public_host,
                country=entry.country,
                via_country=entry.via_country,
                maintenance=entry.maintenance,
                profiles=[
                    AvailableProfileItem(
                        code=profile.code,
                        display_name=profile.display_name,
                        protocol_id=profile.protocol_id,
                        protocol_code=profile.protocol_code,
                        ad_block=profile.ad_block,
                        required_port=(
                            CDN_PORT
                            if (route := routes(entry.code)[0]) and route.tunnel(profile.transport)
                            else profile.required_port
                        ),
                        requires_udp=profile.requires_udp,
                    )
                    for profile in entry.profiles
                ],
            )
            for entry in entries
        ]
    )
