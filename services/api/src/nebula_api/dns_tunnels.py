"""DNS tunnels, one per engine per server at most (docs/runbooks/dns-tunnel.md).

Three engines, each with its own names and key: CottenDNS, StormDNS and Soar.
Each forwards only to its server's VLESS Encryption inbound.

An administrator gives a server the names delegated to it (panel or
`nebula-api set-dns-tunnel`); the control plane keeps them with the tunnel's
key and tells the server's agent, which runs the tunnel server there
(services/vpn-agent api/v1_dns_tunnel.py). The reconcile sweep tells every
agent again, so a rebuilt server or a push that did not get through catches
up by itself. Signed-in apps get the list from GET /v1/dns-tunnel.

The DNS records themselves are in dns_records.py with the deployment's
others; `check` here also asks whether the tunnel answers on port 53.
"""

import asyncio
import base64
import logging
import re
import secrets
import socket
import struct
from collections.abc import Collection
from dataclasses import dataclass
from uuid import UUID, uuid4

import httpx
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat
from sqlalchemy import delete, select

from nebula_api import deployment_settings
from nebula_api.agent_client.client import (
    AgentClientBuilder,
    AgentRejected,
    AgentResponseAmbiguous,
    AgentResponseInvalid,
    AgentUnreachable,
)
from nebula_api.agent_client.models import EngineTunnel, SetDnsTunnelRequest
from nebula_api.auth.audit import add_audit_event
from nebula_api.db.engine import SessionFactory
from nebula_api.dns_records import delegated_to, doh, tunnel_records, url_host
from nebula_api.models import DnsTunnel, VPNServer
from nebula_api.settings import Settings

_LOGGER = logging.getLogger(__name__)

NAME = re.compile(r"^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$")
MAX_NAMES = 4

# Each engine and the letter its default names start with (t1, s1, r1...).
ENGINES = {"cottendns": "t", "stormdns": "s", "soar": "r"}


@dataclass(frozen=True)
class TunnelEntry:
    server_id: UUID
    server_code: str
    public_host: str
    domains: list[str]
    key: str
    engine: str = "cottendns"


def new_key(engine: str) -> str:
    """CottenDNS and StormDNS: AES-256-GCM's 32 characters. Soar: an Ed25519
    seed, base64, which never leaves the control plane and the server."""

    if engine == "soar":
        return base64.b64encode(secrets.token_bytes(32)).decode()
    return secrets.token_hex(16)


def client_key(entry: TunnelEntry) -> str:
    """What an app gets: the shared key, or for Soar the public key only."""

    if entry.engine != "soar":
        return entry.key
    private = Ed25519PrivateKey.from_private_bytes(base64.b64decode(entry.key))
    return base64.b64encode(
        private.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)
    ).decode()


def key_is_valid(engine: str, key: str) -> bool:
    if engine == "soar":
        return re.fullmatch(r"[A-Za-z0-9+/]{43}=", key) is not None
    return re.fullmatch(r"[0-9a-f]{32}", key) is not None


def clean_names(raw: list[str]) -> list[str]:
    """Lower-cased, unique, in order; ValueError for one that is not a name."""

    names: list[str] = []
    for name in (part.strip().lower().rstrip(".") for part in raw):
        if not name or name in names:
            continue
        if len(name) > 253 or not NAME.match(name):
            raise ValueError(f"not a DNS name: {name}")
        names.append(name)
    if len(names) > MAX_NAMES:
        raise ValueError(f"at most {MAX_NAMES} names")
    return names


async def list_tunnels(session_factory: SessionFactory) -> list[TunnelEntry]:
    async with session_factory() as session:
        rows = await session.execute(
            select(DnsTunnel, VPNServer)
            .join(VPNServer, VPNServer.id == DnsTunnel.vpn_server_id)
            .order_by(VPNServer.code, DnsTunnel.engine)
        )
        return [
            TunnelEntry(
                server.id,
                server.code,
                server.public_host,
                list(tunnel.domains),
                tunnel.key,
                tunnel.engine,
            )
            for tunnel, server in rows.tuples()
        ]


async def set_tunnel(
    session_factory: SessionFactory,
    *,
    server_id: UUID,
    domains: list[str],
    key: str | None = None,
    admin_id: UUID | None = None,
    engine: str = "cottendns",
) -> TunnelEntry | None:
    """Give the server these names for this engine (none: no such tunnel). A
    new tunnel gets a new key unless one is given (moving an existing tunnel
    here keeps its key, so apps that hold it keep working). None when there is
    no such server."""

    if engine not in ENGINES:
        raise ValueError(f"unknown DNS tunnel engine: {engine}")

    async with session_factory() as session:
        server = await session.get(VPNServer, server_id)
        if server is None:
            return None
        tunnel = await session.scalar(
            select(DnsTunnel)
            .where(DnsTunnel.vpn_server_id == server_id, DnsTunnel.engine == engine)
            .with_for_update()
        )
        if not domains:
            await session.execute(
                delete(DnsTunnel).where(
                    DnsTunnel.vpn_server_id == server_id, DnsTunnel.engine == engine
                )
            )
            reason = "dns_tunnel_removed"
        elif tunnel is None:
            tunnel = DnsTunnel(
                vpn_server_id=server_id,
                domains=domains,
                key=key or new_key(engine),
                engine=engine,
            )
            session.add(tunnel)
            reason = "dns_tunnel_set"
        else:
            tunnel.domains = domains
            if key:
                tunnel.key = key
            reason = "dns_tunnel_set"
        event = {
            "target_kind": "vpn_server",
            "target_id": server_id,
            "event_code": "server_changed",
            "outcome": "succeeded",
            "request_id": uuid4(),
            "reason_code": reason,
        }
        if admin_id is not None:
            add_audit_event(session, actor_kind="admin", actor_id=admin_id, **event)  # type: ignore[arg-type]
        else:
            # The installer or an operator's shell (nebula-api set-dns-tunnel).
            add_audit_event(session, actor_kind="system", actor_id=None, **event)  # type: ignore[arg-type]
        await session.commit()
        return TunnelEntry(
            server.id,
            server.code,
            server.public_host,
            list(domains),
            tunnel.key if domains and tunnel else "",
            engine,
        )


def default_name(settings: Settings, taken: Collection[str], letter: str = "t") -> str | None:
    """The first free tN beside the API's name (api.example.org: t1.example.org,
    then t2...; sN for StormDNS, rN for Soar), or None when the API's name gives
    no zone to put it in. Short
    on purpose: the client fits its data in what the name leaves of a query,
    and a longer name (t-netherlands...) left it no room to send."""

    host = url_host(settings.api_public_url)
    if host is None or host.count(".") < 2:
        return None
    zone = host.split(".", 1)[1]
    number = 1
    while f"{letter}{number}.{zone}" in taken:
        number += 1
    try:
        return clean_names([f"{letter}{number}.{zone}"])[0]
    except ValueError:
        return None


async def give_default(
    session_factory: SessionFactory, settings: Settings, server_id: UUID
) -> list[TunnelEntry]:
    """A new server's own DNS tunnels, one per engine, so it offers every
    protocol from the start: when the deployment gives them (panel Settings, or
    NEBULA_NEW_SERVER_DNS_TUNNEL) and the server has none. Only where a server
    first appears (enrollment, the first install): a tunnel an administrator
    removed later stays removed."""

    async with session_factory() as session:
        if not (await deployment_settings.read(session, settings)).new_server_dns_tunnel:
            return []
        server = await session.get(VPNServer, server_id)
        if server is None:
            return []
    tunnels = await list_tunnels(session_factory)
    if any(e.server_id == server_id for e in tunnels):
        return []
    taken = {d for e in tunnels for d in e.domains}
    given: list[TunnelEntry] = []
    for engine, letter in ENGINES.items():
        name = default_name(settings, taken, letter)
        if name is None:
            return given
        entry = await set_tunnel(
            session_factory, server_id=server_id, domains=[name], engine=engine
        )
        if entry is not None:
            given.append(entry)
    return given


async def push(
    session_factory: SessionFactory, builder: AgentClientBuilder, server_id: UUID
) -> bool:
    """Tell one server's agent its tunnel (or that it has none). True if taken."""

    async with session_factory() as session:
        server = await session.get(VPNServer, server_id)
        rows = await session.scalars(select(DnsTunnel).where(DnsTunnel.vpn_server_id == server_id))
        by_engine = {tunnel.engine: tunnel for tunnel in rows}
        if server is None:
            return False
        host, port = server.agent_host, server.agent_port
    cotten = by_engine.get("cottendns")
    request = SetDnsTunnelRequest(
        domains=list(cotten.domains) if cotten else [],
        key=cotten.key if cotten else "",
        engines=[
            EngineTunnel(engine=engine, domains=list(tunnel.domains), key=tunnel.key)
            for engine, tunnel in sorted(by_engine.items())
            if engine != "cottendns"
        ],
    )
    try:
        async with builder(host, port) as agent:
            await agent.set_dns_tunnel(request)
    except AgentRejected as error:
        _LOGGER.warning("server %s refused its DNS tunnel: %s", server_id, error)
        return False
    except (AgentUnreachable, AgentResponseAmbiguous, AgentResponseInvalid):
        return False
    return True


async def push_when_up(
    session_factory: SessionFactory,
    builder: AgentClientBuilder,
    server_id: UUID,
    *,
    tries: int = 40,
    every: float = 15.0,
) -> bool:
    """A joining server's tunnels, told as soon as its agent answers: the
    join comes before the agent runs, and the sweep would leave the new
    server without them for up to fifteen minutes. Gives up after `tries`
    (ten minutes by default); the sweep still catches up."""

    for attempt in range(tries):
        if await push(session_factory, builder, server_id):
            return True
        if attempt + 1 < tries:
            await asyncio.sleep(every)
    return False


async def push_all(session_factory: SessionFactory, builder: AgentClientBuilder) -> list[str]:
    """Tell every server's agent its tunnel; the codes of those not reached."""

    async with session_factory() as session:
        servers = (await session.execute(select(VPNServer.id, VPNServer.code))).all()
    results = await asyncio.gather(*(push(session_factory, builder, sid) for sid, _ in servers))
    return [code for (_, code), ok in zip(servers, results, strict=True) if not ok]


def records(name: str, server_ip: str) -> list[tuple[str, str, str]]:
    """The two records the DNS provider needs, as (name, type, value)
    (dns_records.tunnel_records)."""

    return [(r.name, r.type, r.value) for r in tunnel_records(name, server_ip)]


@dataclass(frozen=True)
class Check:
    key: str
    ok: bool
    detail: str


_doh = doh
_delegated_to = delegated_to


def _query(name: str) -> bytes:
    header = struct.pack(">HHHHHH", secrets.randbits(16), 0x0100, 1, 0, 0, 0)
    labels = b"".join(bytes([len(part)]) + part.encode() for part in name.split("."))
    return header + labels + b"\x00" + struct.pack(">HH", 16, 1)  # TXT, IN


async def _answers_on_53(server_ip: str, name: str) -> bool:
    """Whether anything answers a DNS question for the name at the server."""

    def ask() -> bool:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
            udp.settimeout(3)
            udp.sendto(_query(f"{secrets.token_hex(4)}.{name}"), (server_ip, 53))
            try:
                return len(udp.recv(512)) >= 12
            except OSError:
                return False

    return await asyncio.to_thread(ask)


async def check(name: str, public_host: str) -> tuple[str | None, list[Check]]:
    """The server's address, and whether the name reaches it: delegated (as
    the public DNS sees it) and answered on port 53."""

    checks: list[Check] = []
    async with httpx.AsyncClient(timeout=6) as client:
        try:
            addresses = (
                [public_host]
                if re.fullmatch(r"[0-9.]+", public_host)
                else await _doh(client, public_host, "A")
            )
        except httpx.HTTPError:
            addresses = []
        server_ip = addresses[0] if addresses else None
        try:
            nameservers = await _delegated_to(client, name)
            glue = [ip for ns in nameservers for ip in await _doh(client, ns, "A")]
        except httpx.HTTPError:
            nameservers, glue = [], []
    if not nameservers:
        checks.append(Check("delegated", False, f"{name} has no NS record yet"))
    elif server_ip is None or server_ip not in glue:
        checks.append(
            Check("delegated", False, f"{name} points to {', '.join(nameservers)}, not this server")
        )
    else:
        checks.append(Check("delegated", True, f"{name} → {nameservers[0]} → {server_ip}"))
    answered = server_ip is not None and await _answers_on_53(server_ip, name)
    checks.append(
        Check(
            "answers",
            answered,
            "the tunnel answers on port 53"
            if answered
            else "nothing answers on port 53 (firewall, or port 53 owned by another program)",
        )
    )
    return server_ip, checks
