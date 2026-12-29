"""Relays: a server that forwards some of its ports to another (the exit).

The app lists a relay as a server of its own ("Main server via relay") with the
exit's profiles it forwards, at the relay's address and ports. A credential
asked for it is the device's credential on the exit -- the same one the exit
entry hands out -- so device limits, usage and revocation stay the exit's. It
comes back with the relay's address and port; TLS still names the exit, whose
certificate the app checks. Configured with NEBULA_RELAYS; see
docs/runbooks/relay.md.

The relay's own agent checks that the exit's forwarded ports answer from
there, reported as the usage source "relay"; and the relay's server reports
in itself (POST /v1/relays/{code}/up). Either keeps it up for
RELAY_UP_SECONDS; with neither it is listed as under maintenance, rather than
failing to connect without a reason. The report exists because Iran filters
TLS into Iranian servers from abroad at times (2026-11-11, from 16:00 UTC):
the poll from the exit could not reach the relay's agent while the relay,
which only needs the outward way, kept working.
"""

import hmac
import json
import time
from collections.abc import Iterable, Mapping
from dataclasses import replace
from typing import TYPE_CHECKING, Protocol, Self
from uuid import UUID

from fastapi import APIRouter, HTTPException, Request, Response, status
from pydantic import BaseModel, ConfigDict, Field, TypeAdapter, model_validator
from sqlalchemy import select
from sqlalchemy.orm import aliased

from nebula_api.models.topology import RelayRoute, VPNServer
from nebula_api.servers.service import AvailableServerEntry

if TYPE_CHECKING:
    from sqlalchemy.ext.asyncio import AsyncSession

    from nebula_api.db.engine import SessionFactory
    from nebula_api.settings import Settings

_CODE = r"^[a-z0-9][a-z0-9_-]{0,63}$"
RELAY_UP_SECONDS = 90


def report_base(settings: "Settings") -> str:
    """Where relay servers report in: the first CDN name, which Iran reaches
    more often than the API's own address."""

    cdns = settings.cdn_names()
    return f"https://{cdns[0]}" if cdns else str(settings.api_public_url).rstrip("/")


def base_profile(code: str) -> str:
    """The profile an "-adblock" sibling shares its port with."""
    return code.removesuffix("-adblock")


class Relay(BaseModel):
    model_config = ConfigDict(extra="forbid", frozen=True)

    code: str = Field(pattern=_CODE)
    display_name: str = Field(min_length=1, max_length=96)
    # The server the traffic leaves from, and the one forwarding to it.
    exit: str = Field(pattern=_CODE)
    via: str = Field(pattern=_CODE)
    # The relay's public address, and the port it forwards for each of the
    # exit's profiles (codes without "-adblock").
    host: str = Field(min_length=1, max_length=253, pattern=r"^[A-Za-z0-9.:-]+$")
    ports: dict[str, int] = Field(min_length=1)
    # Turned on in the panel; a relay in NEBULA_RELAYS carries what it lists.
    reality: bool = False

    @model_validator(mode="after")
    def check(self) -> Self:
        if self.code in (self.exit, self.via):
            raise ValueError("a relay's code must differ from its exit and via servers")
        for profile, port in self.ports.items():
            if not 1 <= port <= 65535 or profile != base_profile(profile):
                raise ValueError(f"relay port for {profile!r} must be 1-65535, no -adblock")
        return self

    def port_for(self, profile_code: str) -> int | None:
        return self.ports.get(base_profile(profile_code))


def parse_relays(raw: str) -> tuple[Relay, ...]:
    if not raw.strip():
        return ()
    relays = TypeAdapter(list[Relay]).validate_json(raw)
    codes = [relay.code for relay in relays]
    if len(codes) != len(set(codes)):
        raise ValueError("relay codes must be unique")
    return tuple(relays)


class RelayCatalog:
    """The relays added in the admin panel, read from the database at most
    every few seconds: every server list, credential and subscription asks."""

    _FRESH_SECONDS = 15.0

    def __init__(self, session_factory: "SessionFactory") -> None:
        self._session_factory = session_factory
        self._read_at = -1e9
        self._relays: tuple[Relay, ...] = ()

    def forget(self) -> None:
        """After a change in the panel: the next read goes to the database."""
        self._read_at = -1e9

    async def via_of(self, code: str) -> "UUID | None":
        """The relay server of the panel relay [code], read fresh."""
        async with self._session_factory() as session:
            return await session.scalar(
                select(RelayRoute.via_server_id).where(RelayRoute.code == code)
            )

    async def relays(self) -> tuple[Relay, ...]:
        now = time.monotonic()
        if now - self._read_at >= self._FRESH_SECONDS:
            async with self._session_factory() as session:
                self._relays = await load_panel_relays(session)
            self._read_at = now
        return self._relays


async def load_panel_relays(session: "AsyncSession") -> tuple[Relay, ...]:
    """Every relay added in the panel, as the settings would spell it."""
    exit_server = aliased(VPNServer)
    via_server = aliased(VPNServer)
    rows = await session.execute(
        select(RelayRoute, exit_server.code, via_server.code)
        .join(exit_server, exit_server.id == RelayRoute.exit_server_id)
        .join(via_server, via_server.id == RelayRoute.via_server_id)
        .order_by(RelayRoute.created_at)
    )
    return tuple(
        Relay(
            code=route.code,
            display_name=route.display_name,
            exit=exit_code,
            via=via_code,
            host=route.host,
            ports=dict(route.ports),
            reality=route.reality,
        )
        for route, exit_code, via_code in rows
        # A relay just added has no ports until its server's are known.
        if route.ports
    )


async def relay_list(request: Request) -> tuple[Relay, ...]:
    """The relays from NEBULA_RELAYS, then those added in the panel; a code
    set in both is the settings' one."""
    configured: tuple[Relay, ...] = request.app.state.settings.relay_list()
    catalog: RelayCatalog | None = getattr(request.app.state, "relay_catalog", None)
    if catalog is None:
        return configured
    taken = {relay.code for relay in configured}
    return configured + tuple(r for r in await catalog.relays() if r.code not in taken)


def find_relay(relays: Iterable[Relay], server_code: str) -> Relay | None:
    return next((relay for relay in relays if relay.code == server_code), None)


def with_relays(
    entries: list[AvailableServerEntry],
    relays: Iterable[Relay],
    up: set[str],
    *,
    include_maintenance: bool,
    countries: Mapping[str, str] | None = None,
) -> list[AvailableServerEntry]:
    """[entries] plus each relay whose exit the account may use. [countries]
    by server code gives a relay the country it is entered in."""
    by_code = {entry.code: entry for entry in entries}
    listed = list(entries)
    for relay in relays:
        exit_entry = by_code.get(relay.exit)
        if exit_entry is None:
            continue
        maintenance = exit_entry.maintenance or relay.code not in up
        if maintenance and not include_maintenance:
            continue
        # In the order NEBULA_RELAYS lists them, so the best through this
        # relay comes first; a profile left out of it is not offered.
        order = list(relay.ports)
        profiles = sorted(
            (
                # transport=None: never moved onto the CDN route's port.
                replace(profile, required_port=port, transport=None)
                for profile in exit_entry.profiles
                if profile.protocol_code != "wireguard"
                and (port := relay.port_for(profile.code)) is not None
            ),
            key=lambda profile: (order.index(base_profile(profile.code)), profile.code),
        )
        if profiles:
            listed.append(
                AvailableServerEntry(
                    code=relay.code,
                    display_name=relay.display_name,
                    public_host=relay.host,
                    profiles=profiles,
                    maintenance=maintenance,
                    country=exit_entry.country,
                    via_country=(countries or {}).get(relay.via),
                )
            )
    return listed


class _Redis(Protocol):
    async def mget(self, keys: list[str]) -> list[object]: ...
    async def set(self, name: str, value: str, ex: int) -> object: ...


def _key(code: str) -> str:
    return f"nebula:relay-up:{code}"


class RelayHealth:
    def __init__(self, redis: _Redis) -> None:
        self._redis = redis

    async def up(self, relays: Iterable[Relay]) -> set[str]:
        codes = [relay.code for relay in relays]
        if not codes:
            return set()
        values = await self._redis.mget([_key(code) for code in codes])
        return {code for code, value in zip(codes, values, strict=True) if value is not None}

    async def record(self, relays: Iterable[Relay], checked: set[str]) -> None:
        """[checked]: the servers whose agent reached its relay's exit.

        Only ever marks up: a poll that could not reach the relay says nothing
        the relay's own report may not have said since, and the mark expires
        by itself.
        """
        for relay in relays:
            if relay.via in checked:
                await self.mark_up(relay.code)

    async def mark_up(self, code: str) -> None:
        await self._redis.set(_key(code), "1", ex=RELAY_UP_SECONDS)


async def relays_up(request: Request, relays: tuple[Relay, ...]) -> set[str]:
    # No health store (no Redis): no relay is known to work, so none is offered.
    health: RelayHealth | None = getattr(request.app.state, "relay_health", None)
    return await health.up(relays) if health is not None and relays else set()


def with_relay_codes(server_codes: list[str], relays: Iterable[Relay]) -> list[str]:
    """A device holding a credential on an exit holds it for its relays too.

    The app ends a tunnel whose server is not among its device's codes.
    """
    return sorted({*server_codes, *(r.code for r in relays if r.exit in server_codes)})


router = APIRouter(tags=["relays"])


@router.post("/v1/relays/{code}/up", status_code=status.HTTP_204_NO_CONTENT)
async def relay_reports_up(code: str, request: Request) -> Response:
    """A relay's server saying it reaches its exit: the request itself is the
    proof, made the way the relay's traffic goes (from Iran outward).

    The shared token (NEBULA_RELAY_REPORT_TOKEN) is the credential. Without
    one configured, or for a code that is not a relay, nothing is recorded
    and the answer is 404, so the route says nothing about the deployment.
    """
    settings = request.app.state.settings
    expected = settings.relay_report_token.get_secret_value()
    given = request.headers.get("authorization", "").removeprefix("Bearer ")
    relay = find_relay(await relay_list(request), code)
    health: RelayHealth | None = getattr(request.app.state, "relay_health", None)
    if (
        not expected
        or not hmac.compare_digest(given.encode(), expected.encode())
        or relay is None
        or health is None
    ):
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND)
    # One report per relay server: every relay it forwards for is up with it.
    for other in await relay_list(request):
        if other.via == relay.via:
            await health.mark_up(other.code)
    # The answer carries what the relay should be: the control plane cannot
    # always reach an agent inside Iran, but this request always comes out.
    # The relay saves it when it changed and checks it again before applying.
    service = getattr(request.app.state, "topology_admin_service", None)
    via_id = await _panel_via(request, relay.code)
    if service is not None and via_id is not None:
        from nebula_api.topology_admin.service import relay_env

        planned = await service.relay_request(
            via_server_id=via_id, report_base=report_base(settings), report_token=expected
        )
        if planned is not None:
            return Response(content=relay_env(planned[1]), media_type="text/plain")
    return Response(status_code=status.HTTP_204_NO_CONTENT)


async def _panel_via(request: Request, code: str) -> "UUID | None":
    """The relay server of a relay added in the panel; None for NEBULA_RELAYS."""

    catalog: RelayCatalog | None = getattr(request.app.state, "relay_catalog", None)
    if catalog is None:
        return None
    return await catalog.via_of(code)


# Ports a relay is given, in order: those Cloudflare also proxies, which
# filtering sees used for HTTPS all day, then a plain range.
RELAY_PORT_CANDIDATES = (
    2052, 2053, 2082, 2083, 2086, 2087, 2095, 2096, 8443, 8880, 8080, *range(10000, 20000),
)  # fmt: skip
# Not carried through a relay: WireGuard (not forwarded), the DNS tunnel (it
# reaches its server through resolvers) and the ad-block twins (they share
# their profile's port).
_NOT_RELAYED = ("wireguard", "vless-enc-dns")
# Carried only by a relay with REALITY turned on in the panel. A REALITY port
# answers any stranger, and a stranger's connection is forwarded to the decoy
# site; through a relay that is the relay's traffic, both ways, for every
# scanner on the internet (about 19 GB a day measured on one relay).
REALITY_PROFILES = ("vless-reality-vision", "vless-reality-xhttp")
BUSY_SECONDS = 3600
# The usage pass reads every 15 seconds; as long as usage.service.FRESH.
READ_SECONDS = 120


def _in_ranges(port: int, ranges: Iterable[str]) -> bool:
    for span in ranges:
        low, _, high = span.partition("-")
        if low.isdigit() and high.isdigit() and int(low) <= port <= int(high):
            return True
    return False


def pick_relay_ports(
    profiles: Iterable[str], taken: set[int], ranges: Iterable[str]
) -> dict[str, int]:
    """A free port on the relay server for each of [profiles]: never one in
    [taken] (listening there, or another relay's), inside [ranges] (redirected
    elsewhere, Hysteria2's hopping), or given twice."""

    ranges = tuple(ranges)
    free = (p for p in RELAY_PORT_CANDIDATES if p not in taken and not _in_ranges(p, ranges))
    return {profile: next(free) for profile in profiles}


def relayed_profile(code: str, *, reality: bool = False) -> bool:
    if base_profile(code) in REALITY_PROFILES and not reality:
        return False
    return not code.endswith("-adblock") and not any(code.startswith(n) for n in _NOT_RELAYED)


class ServerReads:
    """Which servers' counters were read lately, so "nobody is online" can be
    told from "nobody looked". Expires by itself; nothing else is kept."""

    def __init__(self, redis: _Redis) -> None:
        self._redis = redis

    async def record(self, codes: Iterable[str]) -> None:
        for code in codes:
            await self._redis.set(f"nebula:server-read:{code}", "1", ex=READ_SECONDS)

    async def lately(self, codes: list[str]) -> set[str]:
        if not codes:
            return set()
        values = await self._redis.mget([f"nebula:server-read:{code}" for code in codes])
        return {code for code, value in zip(codes, values, strict=True) if value is not None}


class ServerPorts:
    """What each server last reported taken, kept for an hour: a relay is given
    ports only on a server whose ports are known."""

    def __init__(self, redis: _Redis) -> None:
        self._redis = redis

    async def record(self, busy: dict[str, tuple[frozenset[int], tuple[str, ...]]]) -> None:
        for code, (ports, ranges) in busy.items():
            value = json.dumps({"ports": sorted(ports), "ranges": list(ranges)})
            await self._redis.set(f"nebula:server-ports:{code}", value, ex=BUSY_SECONDS)

    async def taken(self, code: str) -> tuple[set[int], tuple[str, ...]] | None:
        (raw,) = await self._redis.mget([f"nebula:server-ports:{code}"])
        if raw is None:
            return None
        known = json.loads(raw)  # type: ignore[arg-type]
        return set(known["ports"]), tuple(known["ranges"])


async def fill_relay_ports(session_factory: "SessionFactory", ports: ServerPorts) -> list[str]:
    """Gives each panel relay a port for every profile its exit offers and it
    does not carry yet -- a new relay, or an exit that gained a protocol --
    from the free ones on its relay server. Returns "relay:profile=port" for
    each port given. A relay server that has not reported its ports is left
    for the next poll."""

    from nebula_api.models.topology import ProtocolProfile, ServerProtocolCapability
    from nebula_api.models.types import CapabilityState

    given: list[str] = []
    async with session_factory() as session:
        routes = list(await session.scalars(select(RelayRoute).order_by(RelayRoute.created_at)))
        for route in routes:
            offered = [
                code
                for code in (
                    await session.scalars(
                        select(ProtocolProfile.code)
                        .join(
                            ServerProtocolCapability,
                            ServerProtocolCapability.protocol_profile_id == ProtocolProfile.id,
                        )
                        .where(
                            ServerProtocolCapability.vpn_server_id == route.exit_server_id,
                            ServerProtocolCapability.state == CapabilityState.ENABLED.value,
                        )
                        .order_by(ProtocolProfile.code)
                    )
                ).all()
                if relayed_profile(code, reality=route.reality) and code not in route.ports
            ]
            if not offered:
                continue
            via = await session.get(VPNServer, route.via_server_id)
            known = await ports.taken(via.code) if via is not None else None
            if via is None or known is None:
                continue
            listening, ranges = known
            # Every relay on this server, this one included, as it is now.
            on_via = {
                port
                for other in routes
                if other.via_server_id == route.via_server_id
                for port in other.ports.values()
            }
            new = pick_relay_ports(offered, listening | on_via, ranges)
            route.ports = {**route.ports, **new}  # a new dict: the JSON column sees the change
            given += [f"{route.code}:{code}={port}" for code, port in new.items()]
        await session.commit()
    return given
