"""What is wrong on the running servers, for the first server's health check.

A joined server has no mail credentials, so it cannot report its own faults.
The control plane already reaches every agent; `nebula-api server-problems`
asks each one which of its Nebula units have failed and prints one line per
problem, which nebula-agent-healthcheck on the first server mails with its
own (docs/runbooks/monitoring.md). A server whose agent does not answer is a
problem too: that is how a crash-looping agent shows.
"""

import asyncio
from collections.abc import Callable
from dataclasses import dataclass

from sqlalchemy import select

from nebula_api.agent_client.client import AgentClient, AgentClientError, AgentRejected
from nebula_api.db.engine import SessionFactory
from nebula_api.models import VPNServer
from nebula_api.models.types import RUNNING_SERVER_STATES

# Per server; the checks run side by side, so this bounds the whole pass.
_PER_SERVER_SECONDS = 30.0

AgentBuilder = Callable[[str, int], AgentClient]


@dataclass(frozen=True, slots=True)
class Target:
    code: str
    agent_host: str
    agent_port: int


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


async def _one(target: Target, build: AgentBuilder) -> list[str]:
    try:
        async with asyncio.timeout(_PER_SERVER_SECONDS):
            async with build(target.agent_host, target.agent_port) as agent:
                failed = await agent.failed_units()
    except AgentRejected:
        return [f"{target.code}: its agent cannot list its units"]
    except (AgentClientError, TimeoutError):
        return [f"{target.code}: unreachable (its agent does not answer)"]
    # None: an agent from before this question; it still answered, so it runs.
    return [f"{target.code}: {unit} failed" for unit in failed or []]


async def check(found: list[Target], build: AgentBuilder) -> list[str]:
    results = await asyncio.gather(*(_one(target, build) for target in found))
    return [line for lines in results for line in lines]
