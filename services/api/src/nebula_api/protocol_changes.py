"""A protocol change made on a server from the admin panel, acted on here.

The server's root runs its installer with the change and leaves the result
with its agent (topology_admin/protocols_routes.py). Once it is done, the
profiles it turned on are offered here and those it turned off withdrawn --
the first server's installer does that itself, a joined server's cannot --
and the result is acknowledged so it is acted on once. The usage poll does
this every minute for every server; the Protocols page does it too when it
is open. Both repeat safely.
"""

import logging

from nebula_api import server_cdn
from nebula_api.agent_client.client import AgentClient, AgentProtocols
from nebula_api.db.engine import SessionFactory
from nebula_api.topology_seed import (
    disable_server_capability,
    enable_server_capability,
    seed_direct_protocols,
    seed_ss2022_adblock_protocol,
    seed_ss2022_protocol,
)

_LOGGER = logging.getLogger(__name__)

# Each protocol's short name (install.sh, the agent) and its profiles.
PROFILES = {
    "grpc": ("vless-grpc-tls",),
    "ws": ("vless-ws-tls",),
    "tcp": ("vless-tcp-tls",),
    "hysteria": ("hysteria2",),
    "ss2022": ("shadowsocks-2022",),
    "vlessenc": ("vless-enc",),
    "vmess": ("vmess-raw", "vmess-ws"),
    "reality": ("vless-reality-vision", "vless-reality-xhttp"),
}
_DIRECT = frozenset(
    {"vless-enc", "vmess-raw", "vmess-ws", "vless-reality-vision", "vless-reality-xhttp"}
)


async def act_on(sessions: SessionFactory, server_code: str, state: AgentProtocols) -> None:
    """Offer and withdraw what a finished change turned on and off."""

    job = state.job
    if job is None or job.state != "done":
        return
    # The profiles exist only once seeded, as the installer seeds them on
    # the first server: a joined server's protocol would otherwise be "on"
    # and never offered.
    if "shadowsocks-2022" in job.enabled:
        await seed_ss2022_protocol(sessions)
        await seed_ss2022_adblock_protocol(sessions)
    if _DIRECT & set(job.enabled):
        await seed_direct_protocols(sessions)
    for code in job.enabled:
        await enable_server_capability(
            sessions, server_code=server_code, protocol_profile_code=code
        )
        try:
            await enable_server_capability(
                sessions, server_code=server_code, protocol_profile_code=f"{code}-adblock"
            )
        except ValueError:
            _LOGGER.info("%s has no ad-blocking twin to offer on %s", code, server_code)
    for code in job.disabled:
        for each in (code, f"{code}-adblock"):
            await disable_server_capability(
                sessions, server_code=server_code, protocol_profile_code=each
            )
    _LOGGER.info(
        "protocols on %s: offered %s, withdrawn %s", server_code, job.enabled, job.disabled
    )


async def finish(
    sessions: SessionFactory, agent: AgentClient, server_code: str
) -> AgentProtocols | None:
    """Read the server's protocols; a finished change is acted on and
    acknowledged. None from an agent too old to say."""

    state = await agent.protocols()
    if state is None:
        return None
    job = state.job
    if job is not None and job.state in ("done", "failed") and job.job:
        await act_on(sessions, server_code, state)
        await agent.ack_protocols(job.job)
    if job is None or job.state in ("done", "failed"):
        await server_cdn.check(sessions, server_code)
    return state
