"""Real-PostgreSQL proof that a credential's figures are kept per server.

A device keeps one WireGuard key on every server. With one row per key, two
servers' counters took turns being each other's last reading, and each poll
added the whole of one of them again: an account that had moved gigabytes was
shown terabytes.
"""

import asyncio
import os
from collections.abc import Awaitable, Callable
from datetime import UTC, datetime, timedelta
from uuid import uuid4

import pytest
from sqlalchemy import select, text
from sqlalchemy.ext.asyncio import AsyncEngine

from nebula_api.db.engine import create_database_engine, create_session_factory
from nebula_api.models.usage import CredentialUsage
from nebula_api.usage.service import UsageLedger, UsageSample

pytestmark = pytest.mark.skipif(
    not os.environ.get("NEBULA_DATABASE_URL"), reason="PostgreSQL is not configured"
)

START = datetime(2026, 12, 22, 12, 0, tzinfo=UTC)
HOME, AWAY = "home.internal", "away.internal"


def _sample(host: str, identity: str, rx: int, poll: int) -> UsageSample:
    at = START + timedelta(seconds=15 * poll)
    return UsageSample(
        agent_host=host,
        protocol="wireguard",
        identity=identity,
        rx_bytes=rx,
        tx_bytes=0,
        sampled_at=at,
        collected_at=at,
    )


def _run(scenario: Callable[[AsyncEngine, UsageLedger, str], Awaitable[None]]) -> None:
    async def run() -> None:
        engine = create_database_engine(os.environ["NEBULA_DATABASE_URL"])
        marker = uuid4().hex
        try:
            await scenario(engine, UsageLedger(create_session_factory(engine)), marker)
        finally:
            async with engine.begin() as connection:
                await connection.execute(
                    text("DELETE FROM credential_usage WHERE identity LIKE :marker"),
                    {"marker": f"{marker}%"},
                )
            await engine.dispose()

    asyncio.run(run())


async def _totals(engine: AsyncEngine, marker: str) -> dict[str | None, int]:
    async with engine.begin() as connection:
        rows = await connection.execute(
            select(CredentialUsage.agent_host, CredentialUsage.rx_bytes).where(
                CredentialUsage.identity.startswith(marker)
            )
        )
        return {host: int(rx) for host, rx in rows}


def test_one_key_on_two_servers_is_counted_once_on_each() -> None:
    async def scenario(engine: AsyncEngine, ledger: UsageLedger, key: str) -> None:
        for poll in range(5):
            # A device left on one server, now used on the other.
            await ledger.record(
                [_sample(HOME, key, 5_000, poll), _sample(AWAY, key, 10 * poll, poll)]
            )
        assert await _totals(engine, key) == {HOME: 5_000, AWAY: 40}

    _run(scenario)


def test_a_row_from_before_goes_on_with_the_server_that_reports_it() -> None:
    async def scenario(engine: AsyncEngine, ledger: UsageLedger, key: str) -> None:
        async with engine.begin() as connection:
            await connection.execute(
                text(
                    "INSERT INTO credential_usage (id, protocol, identity, rx_bytes, tx_bytes, "
                    "last_rx_reading, last_tx_reading) VALUES (:id, 'wireguard', :key, 900, 0, "
                    "500, 0)"
                ),
                {"id": uuid4(), "key": key},
            )
        await ledger.record([_sample(HOME, key, 600, 0)])
        # Only what is new since the last reading, on the same row.
        assert await _totals(engine, key) == {HOME: 1_000}
        await ledger.record([_sample(AWAY, key, 7, 1)])
        assert await _totals(engine, key) == {HOME: 1_000, AWAY: 7}

    _run(scenario)


def test_two_recordings_of_one_server_do_not_deadlock() -> None:
    async def scenario(engine: AsyncEngine, ledger: UsageLedger, marker: str) -> None:
        samples = [_sample(HOME, f"{marker}{n:03}", 1, 0) for n in range(60)]
        await ledger.record(samples)
        # The poll and a connect at the same moment, the server listing its
        # clients in another order each time.
        for poll in range(1, 11):
            now = [_sample(HOME, sample.identity, poll + 1, poll) for sample in samples]
            await asyncio.gather(ledger.record(now), ledger.record(now[::-1]))
        async with engine.begin() as connection:
            totals = await connection.scalars(
                select(CredentialUsage.rx_bytes).where(CredentialUsage.identity.startswith(marker))
            )
            assert set(totals) == {11}

    _run(scenario)
