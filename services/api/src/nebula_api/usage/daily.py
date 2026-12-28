"""How much each server carried on each day, for the Overview's graph.

Off until an administrator turns it on, and only ever a server's total: no
user, device, protocol or address. Written in the same transaction as the
running totals, from the same differences, so the two cannot disagree.
"""

import logging
from collections.abc import Iterable, Mapping
from dataclasses import dataclass, field
from datetime import UTC, date, datetime, timedelta
from uuid import UUID, uuid4

from sqlalchemy import delete, func, select
from sqlalchemy.dialects.postgresql import insert as postgres_insert
from sqlalchemy.exc import SQLAlchemyError
from sqlalchemy.ext.asyncio import AsyncSession

from nebula_api.models.operations import Setting
from nebula_api.models.topology import VPNServer
from nebula_api.models.usage import ServerDailyTraffic

_LOGGER = logging.getLogger(__name__)

DAILY_TRAFFIC_KEY = "daily_traffic_enabled"

# Fixed, and what docs/privacy.md promises.
KEEP_DAYS = 90


def first_kept_day(now: datetime) -> date:
    """The oldest day of the last [KEEP_DAYS], today included."""

    return now.astimezone(UTC).date() - timedelta(days=KEEP_DAYS - 1)


async def is_on(session: AsyncSession, default: bool) -> bool:
    """What was saved in the panel, or the installation's own choice."""

    saved = await session.scalar(
        select(Setting.boolean_value).where(Setting.key == DAILY_TRAFFIC_KEY)
    )
    return default if saved is None else saved


async def forget_all(session: AsyncSession) -> None:
    await session.execute(delete(ServerDailyTraffic))


@dataclass(slots=True)
class DailyTraffic:
    """What one recording adds: (day, agent address) -> received, sent."""

    added: dict[tuple[date, str], tuple[int, int]] = field(default_factory=dict)

    def add(self, agent_host: str, at: datetime, received: int, sent: int) -> None:
        # The day it was read, by this deployment's clock and not the server's.
        key = (at.astimezone(UTC).date(), agent_host)
        was_received, was_sent = self.added.get(key, (0, 0))
        self.added[key] = (was_received + received, was_sent + sent)

    def seen(self, read: Mapping[str, datetime]) -> None:
        """Servers that answered. One that carried nothing gets a zero, which
        is not the same as a day nobody could read it."""

        for agent_host, at in read.items():
            self.add(agent_host, at, 0, 0)

    async def save(self, session: AsyncSession, *, default_on: bool) -> None:
        """Never fails the recording it is part of: an allowance must be
        counted whatever happens to a graph."""

        try:
            async with session.begin_nested():
                if not await is_on(session, default_on):
                    # Not only when it is switched off: a recording that was
                    # already under way then may have written after that.
                    await forget_all(session)
                elif self.added:
                    await self._write(session)
        except SQLAlchemyError as error:
            _LOGGER.warning("daily traffic not recorded: %s", type(error).__name__)

    async def _write(self, session: AsyncSession) -> None:
        server_of = await _servers_by_host(session, {host for _day, host in self.added})
        rows = sorted(
            (day, server_of[host], received, sent)
            for (day, host), (received, sent) in self.added.items()
            if host in server_of
        )
        if not rows:
            return
        # In one order, so two recordings cannot wait for each other.
        insert = postgres_insert(ServerDailyTraffic).values(
            [
                {
                    "id": uuid4(),
                    "day": day,
                    "server_id": server_id,
                    "received_bytes": received,
                    "sent_bytes": sent,
                }
                for day, server_id, received, sent in rows
            ]
        )
        await session.execute(
            insert.on_conflict_do_update(
                index_elements=["day", "server_id"],
                set_={
                    "received_bytes": ServerDailyTraffic.received_bytes
                    + insert.excluded.received_bytes,
                    "sent_bytes": ServerDailyTraffic.sent_bytes + insert.excluded.sent_bytes,
                    "updated_at": func.now(),
                },
            )
        )


async def _servers_by_host(session: AsyncSession, hosts: Iterable[str]) -> dict[str, UUID]:
    """Counters are kept by agent address. Two servers behind one address
    share them, so the first one added stands for both."""

    rows = await session.execute(
        select(VPNServer.agent_host, VPNServer.id)
        .where(VPNServer.agent_host.in_(sorted(hosts)))
        .order_by(VPNServer.created_at.desc(), VPNServer.id.desc())
    )
    return {host: server_id for host, server_id in rows}


async def daily_traffic(
    session: AsyncSession, *, days: int, now: datetime
) -> list[ServerDailyTraffic]:
    """The last [days] days, today included. A day without a row was not read."""

    first = now.astimezone(UTC).date() - timedelta(days=min(days, KEEP_DAYS) - 1)
    return list(
        await session.scalars(
            select(ServerDailyTraffic)
            .where(ServerDailyTraffic.day >= first)
            .order_by(ServerDailyTraffic.day, ServerDailyTraffic.server_id)
        )
    )
