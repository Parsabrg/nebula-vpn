"""Real-PostgreSQL proof of each server's daily totals: what is counted, what
is not, and that turning them off leaves nothing."""

import asyncio
import os
from collections.abc import Awaitable, Callable
from datetime import UTC, date, datetime, timedelta
from uuid import uuid4

import pytest
from sqlalchemy import text
from sqlalchemy.ext.asyncio import AsyncEngine

from nebula_api.db.engine import create_database_engine, create_session_factory
from nebula_api.retention import RetentionPolicy, prune_history
from nebula_api.usage.daily import daily_traffic
from nebula_api.usage.service import UsageLedger, UsageSample

pytestmark = pytest.mark.skipif(
    not os.environ.get("NEBULA_DATABASE_URL"), reason="PostgreSQL is not configured"
)

EVENING = datetime(2026, 12, 28, 23, 59, 30, tzinfo=UTC)
FIRST, SECOND = date(2026, 12, 28), date(2026, 12, 29)


class Server:
    """One server with one credential."""

    def __init__(self, engine: AsyncEngine) -> None:
        self.engine = engine
        self.sessions = create_session_factory(engine)
        self.marker = uuid4().hex[:12]
        self.host = f"{self.marker}.internal"
        self.ledger = UsageLedger(self.sessions)

    async def run(self, sql: str, **values: object) -> None:
        async with self.engine.begin() as connection:
            await connection.execute(text(sql), values)

    async def save_on(self) -> None:
        await self.run(
            "INSERT INTO settings (id, key, value_type, boolean_value) "
            "VALUES (:id, 'daily_traffic_enabled', 'boolean', true)",
            id=uuid4(),
        )

    async def add(self, port: int = 9443) -> None:
        await self.run(
            "INSERT INTO vpn_servers (id, code, display_name, public_host, agent_host, "
            "agent_port, state) VALUES (:id, :code, :code, 'h.example.test', :host, :port, "
            "'active')",
            id=uuid4(),
            code=f"{self.marker}-{port}",
            host=self.host,
            port=port,
        )

    def sample(self, rx: int, tx: int, at: datetime, who: str = "a") -> UsageSample:
        return UsageSample(
            agent_host=self.host,
            protocol="wireguard",
            identity=f"{self.marker}{who}",
            rx_bytes=rx,
            tx_bytes=tx,
            # A server whose clock is a day ahead does not move the day.
            sampled_at=at + timedelta(days=1),
            collected_at=at,
        )

    async def days(self) -> dict[date, tuple[int, int]]:
        async with self.engine.begin() as connection:
            rows = await connection.execute(
                text(
                    "SELECT day, received_bytes, sent_bytes FROM server_daily_traffic d "
                    "JOIN vpn_servers s ON s.id = d.server_id WHERE s.agent_host = :host"
                ),
                {"host": self.host},
            )
            return {day: (int(rx), int(tx)) for day, rx, tx in rows}


def _run(scenario: Callable[[Server], Awaitable[None]], *, on: bool = True) -> None:
    async def run() -> None:
        engine = create_database_engine(os.environ["NEBULA_DATABASE_URL"])
        server = Server(engine)
        try:
            await server.add()
            if on:
                await server.save_on()
            await scenario(server)
        finally:
            await server.run("DELETE FROM settings WHERE key = 'daily_traffic_enabled'")
            await server.run(
                "DELETE FROM credential_usage WHERE agent_host = :host", host=server.host
            )
            # Its days go with it.
            await server.run("DELETE FROM vpn_servers WHERE agent_host = :host", host=server.host)
            await server.run("DELETE FROM server_daily_traffic")
            await engine.dispose()

    asyncio.run(run())


def test_only_what_is_new_is_counted_on_the_day_it_was_read() -> None:
    async def scenario(server: Server) -> None:
        at = EVENING
        # The first reading ever may be weeks of traffic: none of it is today's.
        await server.ledger.record([server.sample(9_000, 90_000, at)])
        assert await server.days() == {}
        at += timedelta(seconds=15)
        now = [server.sample(9_100, 90_500, at)]
        await server.ledger.record(now)
        # The same reading again, and one from before it, add nothing.
        await server.ledger.record(now)
        await server.ledger.record([server.sample(9_050, 90_100, at - timedelta(seconds=5))])
        assert await server.days() == {FIRST: (100, 500)}
        # Past midnight, and the serving process restarted.
        at += timedelta(seconds=30)
        await server.ledger.record([server.sample(7, 8, at)])
        assert await server.days() == {FIRST: (100, 500), SECOND: (7, 8)}

    _run(scenario)


def test_a_quiet_day_is_a_zero_and_an_unread_one_is_nothing() -> None:
    async def scenario(server: Server) -> None:
        await server.ledger.record([], read={server.host: EVENING})
        await server.ledger.record([], read={"unknown.internal": EVENING + timedelta(days=1)})
        assert await server.days() == {FIRST: (0, 0)}

    _run(scenario)


def test_two_readings_at_once_are_both_counted() -> None:
    async def scenario(server: Server) -> None:
        people = [f"{n:02}" for n in range(20)]
        await server.ledger.record([server.sample(0, 0, EVENING, who) for who in people])
        at = EVENING + timedelta(seconds=1)
        halves = (people[:10], people[10:])
        await asyncio.gather(
            *(server.ledger.record([server.sample(1, 2, at, who) for who in h]) for h in halves)
        )
        assert await server.days() == {FIRST: (20, 40)}

    _run(scenario)


def test_two_servers_behind_one_address_are_not_counted_twice() -> None:
    async def scenario(server: Server) -> None:
        await server.add(port=9444)
        await server.ledger.record([server.sample(0, 0, EVENING)])
        await server.ledger.record([server.sample(5, 6, EVENING + timedelta(seconds=1))])
        async with server.sessions() as session:
            rows = await daily_traffic(session, days=30, now=EVENING)
        assert [(row.received_bytes, row.sent_bytes) for row in rows] == [(5, 6)]

    _run(scenario)


def test_off_keeps_nothing_and_what_the_panel_saved_wins() -> None:
    async def scenario(server: Server) -> None:
        read = {server.host: EVENING}
        await server.ledger.record([], read=read)
        assert await server.days() == {}
        await server.save_on()
        await server.ledger.record([], read=read)
        assert await server.days() == {FIRST: (0, 0)}
        # A row written by a recording already under way when it was turned off
        # goes with the next one.
        await server.run("UPDATE settings SET boolean_value = false")
        await server.ledger.record([], read=read)
        assert await server.days() == {}

    _run(scenario, on=False)


def test_the_installations_own_choice_holds_until_one_is_saved() -> None:
    async def scenario(server: Server) -> None:
        ledger = UsageLedger(server.sessions, daily_traffic=True)
        await ledger.record([], read={server.host: EVENING})
        assert await server.days() == {FIRST: (0, 0)}

    _run(scenario, on=False)


def test_days_past_ninety_are_deleted_whatever_the_run_keeps() -> None:
    async def scenario(server: Server) -> None:
        for ago in (0, 89, 90):
            await server.ledger.record([], read={server.host: EVENING - timedelta(days=ago)})
        async with server.sessions() as session:
            shown = await daily_traffic(session, days=90, now=EVENING)
        assert len(shown) == 2
        await prune_history(
            server.sessions,
            RetentionPolicy(audit_days=36_500, operational_days=36_500),
            now=EVENING,
        )
        assert set(await server.days()) == {FIRST, FIRST - timedelta(days=89)}

    _run(scenario)
