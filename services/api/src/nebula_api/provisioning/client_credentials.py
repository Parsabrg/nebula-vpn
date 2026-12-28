"""A device's Xray credential as an app is sent it: relay, CDN and resolver
applied on top of what the provisioning service holds.

Shared by the device route (devices/routes.py) and subscription links
(subscription.py), so neither route module imports the other.
"""

from uuid import UUID, uuid4

from fastapi import HTTPException, Request, status

from nebula_api import server_cdn
from nebula_api.app_state import service_from
from nebula_api.auth.http import client_network_prefix
from nebula_api.cdn import CDN_PORT, CdnRoute
from nebula_api.devices.schemas import BackupRoute, DirectRoute, XrayClientResponse
from nebula_api.dns_profiles import deployment_dns_for, resolvers_for
from nebula_api.provisioning.service import (
    ProvisioningService,
    RequestXrayClientResult,
    ServerUnderMaintenance,
)
from nebula_api.relays import find_relay, relay_list, relays_up


def to_xray_response(
    result: RequestXrayClientResult,
    route: CdnRoute | None,
    client_dns: list[str] | None = None,
    own: CdnRoute | None = None,
) -> XrayClientResponse:
    # A client that reached the API through the CDN hostname gets tunnel
    # endpoints through it as well; see nebula_api/cdn.py.
    # The server's own address goes with them, for the app to try as well.
    # A profile with its own encryption and no TLS (Shadowsocks-2022, VLESS
    # Encryption, VMess) is dialled at the server itself: the CDN carries TLS.
    # REALITY is direct too: it borrows another site's TLS, which no CDN
    # can carry.
    direct_only = (
        result.protocol != "vless"
        or result.encryption is not None
        or result.transport_security == "reality"
    )
    through = route.tunnel(result.transport) if route and not direct_only else None
    host, ech = through if through else (None, None)
    beside = own.tunnel(result.transport) if own and not direct_only else None
    return XrayClientResponse(
        client_id=result.client_id,
        uuid=result.uuid,
        server_address=host or result.server_address,
        port=CDN_PORT if host else result.port,
        sni=host or result.sni,
        transport=result.transport,
        transport_security="tls" if host else result.transport_security,
        path=result.path,
        service_name=result.service_name,
        obfs_password=result.obfs_password,
        # A CDN route is one TCP port; hopping is for the direct UDP one.
        port_hop=None if host else result.port_hop,
        reality_public_key=result.reality_public_key,
        reality_short_id=result.reality_short_id,
        flow=result.flow,
        protocol=result.protocol,
        method=result.method,
        password=result.password,
        encryption=result.encryption,
        ad_block=result.ad_block,
        ech_config_list=ech,
        direct=(
            DirectRoute(
                server_address=result.server_address,
                port=result.port,
                sni=result.sni,
                first=route.direct_first,
            )
            if host and route
            else None
        ),
        # A joined server's own CDN name (server_cdn.py).
        cdn=(
            BackupRoute(
                server_address=beside[0],
                port=CDN_PORT,
                sni=beside[0],
                ech_config_list=beside[1],
                first=not own.direct_first,
            )
            if beside and own
            else None
        ),
        # Hysteria2 too: its server lets this address through and the host
        # redirects it to the same resolver (install.sh). Without it the
        # phone's lookups left the server in plain text, forged inside Iran.
        client_dns=list(client_dns or []),
    )


async def xray_client_for(
    request: Request,
    *,
    user_id: UUID,
    device_id: UUID,
    server_code: str,
    protocol_profile_code: str,
    rate_limited: bool = True,
    reuse_active: bool = False,
) -> XrayClientResponse:
    """A device's credential for one profile, as the app is sent it.

    Also what a subscription link lists (nebula_api/subscription.py), which
    passes [reuse_active]: an active credential is read back as it is rather
    than applied on the agent again. Raises ProvisioningError and
    AuthStateUnavailable for the caller to word.
    """

    relays = await relay_list(request)
    relay = find_relay(relays, server_code)
    relay_port = relay.port_for(protocol_profile_code) if relay else None
    if relay is not None:
        if relay_port is None:
            raise HTTPException(
                status_code=status.HTTP_404_NOT_FOUND,
                detail="This protocol is not offered through this server",
            )
        if relay.code not in await relays_up(request, relays):
            raise ServerUnderMaintenance("This server is under maintenance. Try again later.")
    # A relay hands out the device's credential on its exit.
    exit_code = relay.exit if relay else server_code
    result = (
        await service_from(
            request,
            "provisioning_service",
            ProvisioningService,
            "WireGuard provisioning is temporarily unavailable",
        ).active_xray_client(
            user_id=user_id,
            device_id=device_id,
            server_code=exit_code,
            protocol_profile_code=protocol_profile_code,
        )
        if reuse_active
        else None
    ) or await service_from(
        request,
        "provisioning_service",
        ProvisioningService,
        "WireGuard provisioning is temporarily unavailable",
    ).request_xray_client(
        user_id=user_id,
        device_id=device_id,
        server_code=exit_code,
        protocol_profile_code=protocol_profile_code,
        request_id=uuid4(),
        network_prefix=client_network_prefix(request),
        rate_limited=rate_limited,
    )
    profile = await service_from(
        request,
        "provisioning_service",
        ProvisioningService,
        "WireGuard provisioning is temporarily unavailable",
    ).dns_profile_for(user_id=user_id, device_id=device_id)
    # The exit's resolver: a relay forwards to it.
    own_dns = await deployment_dns_for(request, relay.exit if relay else server_code)
    if relay is not None and relay_port is not None:
        # Through the relay: its address and port; TLS still names the exit,
        # and hopping is the exit's own port range, not forwarded.
        return to_xray_response(result, None, resolvers_for(profile, own_dns)).model_copy(
            update={
                "server_address": relay.host,
                "port": relay_port,
                "port_hop": None,
                "relayed": True,
            }
        )
    route, own = (await server_cdn.routes(request))(server_code)
    return to_xray_response(result, route, resolvers_for(profile, own_dns), own)
