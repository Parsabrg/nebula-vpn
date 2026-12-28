"""Subscription links: an account's servers for other apps (iOS above all).

Streisand, V2Box, Hiddify, FoXray and v2rayNG read a URL that answers with
base64 share links, one per line, plus a `subscription-userinfo` header they
show as a usage bar. Nebula has no iOS app (it needs a paid Apple account),
so this is how an iPhone or iPad uses a Nebula account.

A link is a device of the account (platform "ios", see
UserAuthService.new_subscription): its credentials are its own, it counts
against the device limit, and revoking it under Devices ends the link.
"""

import asyncio
import base64
import json
import time
from typing import Annotated
from urllib.parse import quote, urlencode, urlsplit
from uuid import UUID, uuid4

from fastapi import APIRouter, Depends, HTTPException, Request, Response, status

from nebula_api.account.service import AccountService
from nebula_api.app_state import service_from
from nebula_api.auth.http import (
    apply_auth_response_headers,
    client_network_prefix,
    require_json_request,
)
from nebula_api.auth.redis_state import AuthStateUnavailable
from nebula_api.auth.schemas import SubscriptionLinkRequest
from nebula_api.auth.user_authorization import require_user_session
from nebula_api.auth.user_routes import raise_public_auth_error
from nebula_api.auth.user_service import (
    AuthenticatedUser,
    AuthenticationRejected,
    DeviceLimitReached,
    UserAuthService,
)
from nebula_api.devices.schemas import XrayClientResponse
from nebula_api.provisioning.client_credentials import xray_client_for
from nebula_api.provisioning.service import (
    ProvisioningError,
    ProvisioningRateLimited,
    ProvisioningService,
)
from nebula_api.qr import qr_svg
from nebula_api.relays import relay_list, relays_up, with_relays
from nebula_api.servers.service import AvailableServerEntry, ServerDiscoveryService
from nebula_api.topology_seed import WIREGUARD_PROTOCOL_CODE

router = APIRouter(tags=["subscription"])

# Not something a share link can carry: it needs the app's own engine.
_SKIPPED_PROFILES = frozenset({"vless-enc-dns"})
# Apps fetch every few hours, and each fetch asks for one credential per
# protocol, against the account's 100 provisioning requests per 15 minutes.
# ponytail: per process, so each API worker keeps its own; Redis if it runs several.
_CACHE_SECONDS = 15 * 60
_cache: dict[UUID, tuple[float, str]] = {}
_CACHE_MAX = 5_000
# The build under way for each link. A new link's first build applies a
# credential per protocol on every server, which takes a minute or more:
# longer than v2rayNG waits (15 s). So it starts when the link is made, a
# fetch meanwhile waits on that same build rather than starting another, and
# a fetch that gives up leaves it running, so the next one is answered at once.
# ponytail: per process, like _cache.
_builds: dict[UUID, asyncio.Task[tuple[list[str], bool]]] = {}
# The links each build has so far. Even started when the link is made, a
# first build can outlast v2rayNG's 15 s once the person pastes the link
# there, so a fetch waits this long and then takes what is ready, uncached:
# the app has servers, and its next refresh gets them all.
_partial: dict[UUID, list[str]] = {}
_FIRST_ANSWER_SECONDS = 10.0


def _remember(device_id: UUID, links: list[str]) -> None:
    now = time.monotonic()
    if len(_cache) >= _CACHE_MAX:
        # Expired ones first; if none, the cache starts over.
        for stale in [key for key, (until, _) in _cache.items() if until <= now]:
            del _cache[stale]
        if len(_cache) >= _CACHE_MAX:
            _cache.clear()
    _cache[device_id] = (now + _CACHE_SECONDS, _encoded(links))


def _encoded(links: list[str]) -> str:
    return base64.b64encode("\n".join(links).encode()).decode()


def _build(
    request: Request, user_id: UUID, device_id: UUID
) -> asyncio.Task[tuple[list[str], bool]]:
    """The build for this link: the one under way, else a new one. A full
    one is cached when it ends, whether or not anyone still waits for it."""

    task = _builds.get(device_id)
    if task is not None:
        return task
    sink: list[str] = []
    task = asyncio.create_task(_links(request, user_id, device_id, sink))
    _builds[device_id] = task
    _partial[device_id] = sink

    def done(finished: asyncio.Task[tuple[list[str], bool]]) -> None:
        if _builds.get(device_id) is finished:
            del _builds[device_id]
        if _partial.get(device_id) is sink:
            del _partial[device_id]
        if finished.cancelled() or finished.exception() is not None:
            return
        links, complete = finished.result()
        if complete:
            _remember(device_id, links)

    task.add_done_callback(done)
    return task


@router.post("/v1/account/subscription")
async def new_subscription(
    request: Request,
    response: Response,
    principal: Annotated[AuthenticatedUser, Depends(require_user_session)],
) -> dict[str, str]:
    """A new link; the account's previous one stops working."""

    try:
        secret = await service_from(request, "user_auth_service", UserAuthService).new_subscription(
            user_id=principal.user_id, request_id=uuid4()
        )
    except DeviceLimitReached as error:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN, detail="device_limit_reached"
        ) from error
    except AuthenticationRejected as error:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN) from error
    apply_auth_response_headers(response)
    return await _made(request, secret)


@router.post("/v1/auth/subscription")
async def subscription_without_the_app(
    payload: SubscriptionLinkRequest, request: Request, response: Response
) -> dict[str, str]:
    """The same for somebody who has only a browser: the pairing page's last
    step. Email and password in, the link and its QR code out."""

    require_json_request(request)
    try:
        secret = await service_from(
            request, "user_auth_service", UserAuthService
        ).subscription_for_password(
            identifier=payload.identifier,
            password=payload.password.get_secret_value(),
            network_prefix=client_network_prefix(request),
            request_id=uuid4(),
        )
    except (AuthenticationRejected, AuthStateUnavailable) as error:
        raise_public_auth_error(error)
    apply_auth_response_headers(response)
    made = await _made(request, secret)
    own = str(request.app.state.settings.api_public_url).rstrip("/")
    url = made.get("url") or f"{own}{made['path']}"
    return {"url": url, "qr_svg": qr_svg(url)}


async def _made(request: Request, secret: str) -> dict[str, str]:
    # Its credentials, before another app first asks for them.
    owner = await service_from(request, "user_auth_service", UserAuthService).subscription_owner(
        secret
    )
    if owner is not None:
        _build(request, *owner)
    path = f"/v1/sub/{secret}"
    url = await _link_base(request)
    return {"path": path, "url": f"{url}{path}"} if url else {"path": path}


SUBSCRIPTION_HOST = "subscription_host"
AUTOMATIC = "auto"
# ponytail: a node's own TLS site is on 8445 unless install.sh moved it to
# 443; port it from the node if one ever is.
_NODE_SITE_PORT = 8445


async def link_options(request: Request) -> list[tuple[str, str]]:
    """The addresses an administrator may give subscription links, with a
    label each: Automatic first, then the CDN, each relay server (they pass
    /v1/sub/ on to here, relay-apply.sh), then this server's own name."""

    options = [
        (AUTOMATIC, "Automatic: a relay server in Iran while it is up, else the CDN"),
    ]
    settings = request.app.state.settings
    for cdn in settings.cdn_names():
        options.append((cdn, f"CDN ({cdn})"))
    topology = getattr(request.app.state, "topology_admin_service", None)
    relays = await relay_list(request)
    if topology is not None and relays:
        servers, _ = await topology.relay_context()
        for relay in relays:
            via = servers.get(relay.via)
            if via is not None and via[2]:
                host = f"{via[2]}:{_NODE_SITE_PORT}"
                if host not in (value for value, _ in options):
                    options.append((host, f"{via[1]}, relay server ({host})"))
    own = urlsplit(str(settings.api_public_url)).netloc
    if own and own not in (value for value, _ in options):
        options.append((own, f"This server's own address ({own})"))
    return options


async def _link_base(request: Request) -> str | None:
    """Where other apps should fetch a link: what an administrator chose in
    the panel, else (Automatic) a relay server in Iran while its relay is up,
    else the CDN, else None (the app then uses whichever address it reached
    the API on). From Iran the server's own address and the CDN are often
    blocked."""

    topology = getattr(request.app.state, "topology_admin_service", None)
    chosen = await topology.choice(SUBSCRIPTION_HOST) if topology is not None else None
    if chosen and chosen != AUTOMATIC:
        if chosen in (value for value, _ in await link_options(request)):
            return f"https://{chosen}"
    relays = await relay_list(request)
    if relays and topology is not None:
        up = await relays_up(request, relays)
        servers, _ = await topology.relay_context()
        for relay in relays:
            via = servers.get(relay.via)
            if relay.code in up and via is not None and via[2]:
                return f"https://{via[2]}:{_NODE_SITE_PORT}"
    settings = request.app.state.settings
    cdns = settings.cdn_names()
    return f"https://{cdns[0]}" if cdns else None


@router.get("/v1/sub/{secret}")
async def subscription(secret: str, request: Request) -> Response:
    owner = await service_from(request, "user_auth_service", UserAuthService).subscription_owner(
        secret
    )
    if owner is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND)
    user_id, device_id = owner
    account = await service_from(request, "account_service", AccountService).get_account(user_id)
    if account is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND)

    now = time.monotonic()
    cached = _cache.get(device_id)
    if cached is not None and cached[0] > now:
        body = cached[1]
    else:
        try:
            # Shielded: a fetch that is given up on leaves the build running.
            build = _build(request, user_id, device_id)
            try:
                links, complete = await asyncio.wait_for(
                    asyncio.shield(build), _FIRST_ANSWER_SECONDS
                )
            except TimeoutError:
                links, complete = list(_partial.get(device_id, ())), False
                if not links:
                    # Nothing ready yet: an answer late beats an empty one.
                    links, complete = await asyncio.shield(build)
        except ProvisioningRateLimited:
            # Fetched too often: the last answer while there is one.
            if cached is None:
                raise HTTPException(status_code=status.HTTP_429_TOO_MANY_REQUESTS) from None
            links, complete = [], False
        # A profile that failed this time (an agent briefly down): the last
        # full answer, rather than a short or empty list some apps would
        # replace their saved servers with.
        body = cached[1] if not complete and cached is not None else _encoded(links)

    expire = int(account.expires_at.timestamp()) if account.expires_at else 0
    return Response(
        content=body,
        media_type="text/plain",
        headers={
            # The usage bar: these apps all read this panel header.
            "subscription-userinfo": (
                f"upload=0; download={account.used_bytes}; "
                f"total={account.quota_bytes or 0}; expire={expire}"
            ),
            "profile-title": "base64:" + base64.b64encode(b"Nebula").decode(),
            "profile-update-interval": "6",
            "cache-control": "no-store",
        },
    )


async def _links(
    request: Request, user_id: UUID, device_id: UUID, sink: list[str] | None = None
) -> tuple[list[str], bool]:
    """The share links, and whether every profile was had. Each link is also
    added to [sink] as soon as it is had."""

    servers = await service_from(
        request, "server_discovery_service", ServerDiscoveryService
    ).list_available_servers(user_id, include_maintenance=False)
    relays = await relay_list(request)
    if relays:
        servers = with_relays(
            servers, relays, await relays_up(request, relays), include_maintenance=False
        )
    # Counted once for the whole build; its protocols are not counted again.
    await service_from(
        request, "provisioning_service", ProvisioningService
    ).require_subscription_build(device_id)

    async def server_links(server: AvailableServerEntry) -> tuple[list[str], bool]:
        # One profile after another: a server's agent applies one at a time
        # anyway. Only a credential not yet active reaches the agent at all.
        links: list[str] = []
        complete = True
        for profile in server.profiles:
            if (
                profile.protocol_code == WIREGUARD_PROTOCOL_CODE
                or profile.code in _SKIPPED_PROFILES
            ):
                continue
            try:
                credential = await xray_client_for(
                    request,
                    user_id=user_id,
                    device_id=device_id,
                    server_code=server.code,
                    protocol_profile_code=profile.code,
                    rate_limited=False,
                    reuse_active=True,
                )
            except (ProvisioningError, AuthStateUnavailable, HTTPException):
                # One profile that cannot be had leaves the others listed.
                complete = False
                continue
            name = f"{server.display_name} | {profile.display_name}"
            for route, route_name in _routes(credential, name):
                link = share_link(route, route_name)
                if link is not None:
                    links.append(link)
                    if sink is not None:
                        sink.append(link)
        return links, complete

    # Servers side by side, so one slow agent does not hold up the others.
    built = await asyncio.gather(*(server_links(server) for server in servers))
    return [link for links, _ in built for link in links], all(ok for _, ok in built)


def _routes(c: XrayClientResponse, name: str) -> list[tuple[XrayClientResponse, str]]:
    """Each way to reach [c]'s server, under its own name: other apps do not
    move from one to the other by themselves, so both are listed."""

    if c.cdn is not None:
        # A joined server's own CDN name; port hopping is the address's.
        there = c.cdn.model_dump(exclude={"first"})
        cdn = c.model_copy(update={**there, "port_hop": None, "cdn": None})
        both = [(c.model_copy(update={"cdn": None}), name), (cdn, f"{name} (CDN)")]
        return both[::-1] if c.cdn.first else both
    if c.direct is None:
        return [(c, name)]
    own = c.direct.model_dump(exclude={"first"})
    direct = c.model_copy(update={**own, "ech_config_list": None, "direct": None})
    both = [(direct, name), (c, f"{name} (CDN)")]
    return both if c.direct.first else both[::-1]


def share_link(c: XrayClientResponse, name: str) -> str | None:
    """[c] as the share link other clients import; None for a kind they lack."""

    fragment = "#" + quote(name, safe="")
    host = f"[{c.server_address}]" if ":" in c.server_address else c.server_address
    if c.transport == "hysteria":
        hysteria = {"sni": c.sni}
        if c.obfs_password:
            hysteria |= {"obfs": "salamander", "obfs-password": c.obfs_password}
        if c.port_hop:
            hysteria["mport"] = c.port_hop
        # user:pass, as the app sends it: a joined server's Hysteria2 takes
        # only its userpass form, while the bare UUID worked on the first only.
        auth = quote(f"{c.uuid}:{c.uuid}", safe=":")
        return f"hysteria2://{auth}@{host}:{c.port}/?{urlencode(hysteria)}{fragment}"
    if c.protocol == "shadowsocks":
        user = base64.urlsafe_b64encode(f"{c.method}:{c.password}".encode()).decode().rstrip("=")
        return f"ss://{user}@{host}:{c.port}{fragment}"
    network = {"raw": "tcp", "websocket": "ws"}.get(c.transport, c.transport)
    if c.protocol == "vmess":
        return (
            "vmess://"
            + base64.b64encode(
                json.dumps(
                    {
                        "v": "2",
                        "ps": name,
                        "add": c.server_address,
                        "port": str(c.port),
                        "id": str(c.uuid),
                        "aid": "0",
                        "scy": "auto",
                        "net": network,
                        "type": "none",
                        "host": c.sni if network == "ws" else "",
                        "path": c.path or "",
                        "tls": "tls" if c.transport_security == "tls" else "",
                        "sni": c.sni if c.transport_security == "tls" else "",
                    },
                    separators=(",", ":"),
                ).encode()
            ).decode()
        )
    if c.protocol not in ("vless", "trojan"):
        return None
    query: dict[str, str] = {"type": network, "security": c.transport_security}
    if c.protocol == "vless":
        query["encryption"] = c.encryption or "none"
    if c.transport_security in ("tls", "reality"):
        query |= {"sni": c.sni, "fp": "chrome"}
    if c.transport_security == "reality":
        query |= {"pbk": c.reality_public_key or "", "sid": c.reality_short_id or ""}
    if c.ech_config_list:
        query["ech"] = c.ech_config_list
    if c.flow:
        query["flow"] = c.flow
    if network in ("ws", "xhttp"):
        query["path"] = c.path or "/"
        query["host"] = c.sni
    if network == "grpc":
        query |= {"serviceName": c.service_name or "", "mode": "gun"}
    secret = quote((c.password if c.protocol == "trojan" else str(c.uuid)) or "", safe="")
    return f"{c.protocol}://{secret}@{host}:{c.port}?{urlencode(query)}{fragment}"
