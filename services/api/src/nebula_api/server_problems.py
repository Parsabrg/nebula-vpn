"""What is wrong on the running servers, for the first server's health check.

A joined server has no mail credentials, so it cannot report its own faults.
The control plane already reaches every agent; `nebula-api server-problems`
asks each one which of its Nebula units have failed and what its own security
check last found (an open door, traffic over the limit, which it is handed
from the admin panel here), and prints one line per problem, which
nebula-agent-healthcheck on the first server mails with its own
(docs/runbooks/monitoring.md). A server whose agent does not answer is a
problem too: that is how a crash-looping agent shows.
"""

import asyncio
import ipaddress
from collections.abc import Callable
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta

from sqlalchemy import select

from nebula_api.agent_client.client import AgentClient, AgentClientError, AgentRejected
from nebula_api.db.engine import SessionFactory
from nebula_api.dns_records import public_ip
from nebula_api.models import VPNServer
from nebula_api.models.types import RUNNING_SERVER_STATES

# Per server; the checks run side by side, so this bounds the whole pass.
_PER_SERVER_SECONDS = 30.0
# The health check runs every 20 minutes; three missed runs is a problem.
_STALE_AFTER = timedelta(hours=1)

AgentBuilder = Callable[[str, int], AgentClient]


@dataclass(frozen=True, slots=True)
class Target:
    code: str
    agent_host: str
    agent_port: int

    @property
    def local(self) -> bool:
        """The control plane's own server, whose agent it reaches at a private
        address. A name is never taken for it: a joined server given one
        must not have its findings dropped."""
        try:
            ipaddress.ip_address(self.agent_host)
        except ValueError:
            return False
        return not public_ip(self.agent_host)


async def targets(sessions: SessionFactory) -> list[Target]:
    async with sessions() as session:
        rows = (
            await session.execute(
                select(VPNServer.code, VPNServer.agent_host, VPNServer.agent_port)
                .where(VPNServer.state.in_(RUNNING_SERVER_STATES))
                .order_by(VPNServer.code)
            )
        ).all()
    return [Target(code, host, port) for code, host, port in rows]


async def _one(
    target: Target, build: AgentBuilder, traffic_gb_per_day: int | None, now: datetime
) -> list[str]:
    try:
        async with asyncio.timeout(_PER_SERVER_SECONDS):
            async with build(target.agent_host, target.agent_port) as agent:
                failed = await agent.failed_units()
                try:
                    security = await agent.security(traffic_gb_per_day)
                except AgentRejected:
                    security = (None, [("its agent cannot report its security checks", "")])
    except AgentRejected:
        return [f"{target.code}: its agent cannot list its units"]
    except (AgentClientError, TimeoutError):
        return [f"{target.code}: unreachable (its agent does not answer)"]
    # None: an agent from before these questions; it still answered, so it runs.
    lines = [f"{target.code}: {unit} failed" for unit in failed or []]
    if security is not None:
        checked, findings = security
        # This server's own health check mails its findings itself; it was
        # asked only to hand its agent the traffic limit.
        if not target.local:
            lines += [f"{target.code}: {summary}" for summary, _ in findings]
        stale = _stale(checked, now)
        if stale:
            lines.append(f"{target.code}: {stale}")
    return lines


def _stale(checked: str | None, now: datetime) -> str | None:
    """A health check that stopped reporting is a problem of its own.
    ponytail: none yet (a new server, or a check that never ran) is not
    reported; the failed-unit question covers a check unit that fails."""

    if checked is None:
        return None
    try:
        when = datetime.fromisoformat(checked)
    except ValueError:
        return "its security check reported a time that cannot be read"
    if now - when > _STALE_AFTER:
        return f"its security check has not run since {when:%Y-%m-%d %H:%M} UTC"
    return None


async def check(
    found: list[Target],
    build: AgentBuilder,
    traffic_gb_per_day: int | None = None,
    now: datetime | None = None,
) -> list[str]:
    at = now or datetime.now(UTC)
    results = await asyncio.gather(
        *(_one(target, build, traffic_gb_per_day, at) for target in found)
    )
    return [line for lines in results for line in lines]
