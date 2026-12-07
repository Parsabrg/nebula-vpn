"""Serve the traffic counters the control plane accumulates.

Read-only, so it bypasses the idempotency ledger the mutating routes use --
there is nothing to replay, and a repeated poll is meant to return fresh
numbers rather than a stored answer.

Deliberately reports every counter the host can see rather than only those the
control plane currently knows about. A credential the control plane has
forgotten but the server is still serving is exactly the discrepancy worth
being able to notice, and filtering here would hide it.
"""

import asyncio
import logging
from collections.abc import Awaitable
from pathlib import Path
from typing import Annotated

from fastapi import APIRouter, Depends, Request
from pydantic import BaseModel, Field

from nebula_agent.drivers.hysteria_config_store import (
    TRAFFIC_STATS_PORT,
    traffic_stats_secret,
)
from nebula_agent.drivers.xray_config_store import STATS_API_PORT
from nebula_agent.enrollment import served_profiles
from nebula_agent.settings import Settings, parse_dns_redirect
from nebula_agent.usage import (
    UsageSample,
    collect_hysteria_usage,
    collect_wireguard_usage,
    collect_xray_usage,
)

router = APIRouter(prefix="/v1/usage", tags=["usage"])
_LOGGER = logging.getLogger(__name__)


class UsageSampleModel(BaseModel):
    protocol: str
    identity: str
    rx_bytes: int = Field(ge=0)
    tx_bytes: int = Field(ge=0)
    sampled_at: str


class UsageResponse(BaseModel):
    samples: list[UsageSampleModel]
    # Which sources answered. A source that failed reports no samples, which
    # is indistinguishable from a source with nothing to report -- and those
    # mean very different things when a user's usage suddenly stops growing.
    sources_read: list[str]
    sources_failed: list[str]
    # The protocol profiles this server serves, so the control plane offers
    # a protocol turned on here without anyone telling it (usage/poll.py).
    served_profiles: list[str] = []
    # What is taken on this server, so the control plane gives a relay only
    # free ports: every port something listens on (TCP or UDP), and the
    # ranges redirected elsewhere (Hysteria2's hopping, "20000-50000").
    listening_ports: list[int] = []
    reserved_ranges: list[str] = []


RELAY_CHECK_SECONDS = 3.0

# /proc/net/{tcp,udp}[6] state of a listening socket: LISTEN, and for UDP the
# unconnected state a bound socket sits in.
_LISTENING = (("tcp", "0A"), ("tcp6", "0A"), ("udp", "07"), ("udp6", "07"))


def listening_ports(root: Path = Path("/proc/net"), kind: str = "") -> list[int]:
    """Every local port something listens on, TCP or UDP (or only `kind`,
    "tcp" or "udp"); /proc needs no privilege."""

    ports: set[int] = set()
    for name, state in _LISTENING:
        if not name.startswith(kind):
            continue
        try:
            lines = (root / name).read_text().splitlines()[1:]
        except OSError:
            continue
        for line in lines:
            fields = line.split()
            if len(fields) > 3 and fields[3] == state:
                ports.add(int(fields[1].rsplit(":", 1)[1], 16))
    return sorted(ports)


async def _answers(target: str) -> bool:
    host, _, port = target.rpartition(":")
    try:
        _, writer = await asyncio.wait_for(
            asyncio.open_connection(host, int(port)), RELAY_CHECK_SECONDS
        )
    except (OSError, TimeoutError):
        return False
    writer.close()
    return True


async def check_relay(targets: str) -> list[UsageSample]:
    """Raise unless one of the relayed server's ports answers from here."""
    names = targets.split(",")
    answered = await asyncio.gather(*(_answers(t) for t in names))
    for name, ok in zip(names, answered, strict=True):
        if not ok:
            _LOGGER.warning("relay target %s did not answer", name)
    if not any(answered):
        raise ConnectionError("no relay target answered")
    return []


# A query for "cloudflare.com" A: any answer with our ID means the resolver
# is up, whatever it says.
_DNS_QUERY = bytes.fromhex("4e42010000010000000000000a636c6f7564666c61726503636f6d0000010001")


class _Answer(asyncio.DatagramProtocol):
    def __init__(self) -> None:
        self.got: asyncio.Future[bytes] = asyncio.get_running_loop().create_future()

    def datagram_received(self, data: bytes, addr: object) -> None:
        if not self.got.done():
            self.got.set_result(data)


async def check_resolver(target: str) -> list[UsageSample]:
    """Raise unless the resolver the tunnels' DNS is redirected to answers."""
    host, _, port = target.rpartition(":")
    loop = asyncio.get_running_loop()
    transport, protocol = await loop.create_datagram_endpoint(
        _Answer, remote_addr=(host, int(port))
    )
    try:
        transport.sendto(_DNS_QUERY)
        answer = await asyncio.wait_for(protocol.got, RELAY_CHECK_SECONDS)
    finally:
        transport.close()
    if answer[:2] != _DNS_QUERY[:2]:
        raise ConnectionError("the resolver answered something else")
    return []


def get_settings(request: Request) -> Settings:
    settings: Settings = request.app.state.settings
    return settings


@router.post("/collect", response_model=UsageResponse)
async def collect_usage(
    settings: Annotated[Settings, Depends(get_settings)],
) -> UsageResponse:
    samples: list[UsageSample] = []
    read: list[str] = []
    failed: list[str] = []

    async def gather(name: str, source: Awaitable[list[UsageSample]]) -> None:
        try:
            collected = await source
        except Exception:
            # One unreadable source must not fail a poll that can still
            # report the others; the caller is told which failed.
            _LOGGER.exception("usage collection failed for %s", name)
            failed.append(name)
            return
        samples.extend(collected)
        read.append(name)

    await gather(
        "wireguard",
        collect_wireguard_usage(wg_binary=str(settings.wg_binary), interface=settings.wg_interface),
    )

    if settings.xray_enabled:
        # Address comes from the same constants the config store renders, so
        # the poller and the listener cannot drift apart.
        await gather(
            "xray",
            collect_xray_usage(
                xray_binary=str(settings.xray_binary),
                api_address=f"{settings.xray_api_host}:{STATS_API_PORT}",
            ),
        )

    hysteria_profile = settings.hysteria_server_profile()
    if hysteria_profile is not None:
        await gather(
            "hysteria2",
            collect_hysteria_usage(
                api_url=f"http://{settings.xray_api_host}:{TRAFFIC_STATS_PORT}/traffic",
                # Derived the same way the config store derives it, for the
                # same reason: one derivation, no stored secret to rotate.
                secret=traffic_stats_secret(hysteria_profile),
            ),
        )

    # The control plane hands out the redirected DNS address only for
    # servers where this reads: a server without its resolver would get
    # every tunnel's DNS blackholed.
    redirect = parse_dns_redirect(settings.xray_dns_redirect)
    if redirect is not None:
        await gather("dns", check_resolver(redirect[1]))

    if settings.relay_check_targets:
        await gather("relay", check_relay(settings.relay_check_targets))

    return UsageResponse(
        samples=[
            UsageSampleModel(
                protocol=sample.protocol,
                identity=sample.identity,
                rx_bytes=sample.rx_bytes,
                tx_bytes=sample.tx_bytes,
                sampled_at=sample.sampled_at.isoformat(),
            )
            for sample in samples
        ],
        sources_read=read,
        sources_failed=failed,
        served_profiles=served_profiles(settings),
        listening_ports=listening_ports(),
        reserved_ranges=[r for r in (settings.xray_hysteria_hop_ports,) if r],
    )
