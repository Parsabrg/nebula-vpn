"""When an allowance starts again by itself."""

import asyncio
import os
from datetime import UTC, datetime, timedelta
from typing import Any, cast
from uuid import UUID, uuid4

import pytest
from sqlalchemy import text

from nebula_api.auth.redis_state import RedisAuthState
from nebula_api.db.engine import create_database_engine, create_session_factory
from nebula_api.settings import Settings
from nebula_api.usage.enforcement import enforce_traffic_quotas
from nebula_api.usage.quota import grant_traffic_quota
from nebula_api.usage.renewal import next_renewal, renew_traffic_quotas
from nebula_api.usage.service import AccountUsage, UsageService
from nebula_api.user_management.service import RenewalNotSet, UserManagementService


@pytest.mark.parametrize(
    ("day", "after", "due"),
    [
        (15, "2027-01-10T09:00", "2027-01-15"),
        # Due at that very moment: the next one, or it would renew for ever.
        (15, "2027-01-15T00:00", "2027-02-15"),
        (31, "2027-01-31T00:00", "2027-02-28"),
        # And back to the 31st, not the 28th for good.
        (31, "2027-02-28T00:00", "2027-03-31"),
        (30, "2028-02-01T00:00", "2028-02-29"),
        (1, "2027-12-05T00:00", "2028-01-01"),
    ],
)
def test_the_next_renewal(day: int, after: str, due: str) -> None:
    moment = datetime.fromisoformat(after).replace(tzinfo=UTC)
    assert next_renewal(day, moment) == datetime.fromisoformat(due).replace(tzinfo=UTC)


GB = 1024**3


@pytest.mark.skipif(
    not os.environ.get("NEBULA_DATABASE_URL"), reason="PostgreSQL is not configured"
)
def test_a_due_allowance_renews_once_and_is_not_cut_off() -> None:
    engine = create_database_engine(os.environ["NEBULA_DATABASE_URL"])
    sessions = create_session_factory(engine)
    service = UserManagementService(sessions, cast(RedisAuthState, None), Settings(env="test"))
    now = datetime.now(UTC)
    unique = uuid4().hex[:10]
    ids = {name: uuid4() for name in ("spent", "not_due", "off", "disabled", "changed")}
    due = now - timedelta(days=95)
    on_read: dict[UUID, Any] = {}

    class Usage:
        """150 GB ever, 100 GB of it on the allowance before this one."""

        async def usage_for_user(self, user_id: UUID) -> AccountUsage:
            if user_id in on_read:
                await on_read.pop(user_id)
            quota, baseline = await row(user_id, "traffic_quota_bytes, traffic_baseline_bytes")
            return AccountUsage(150 * GB, 0, quota_bytes=quota, baseline_bytes=baseline)

    usage = cast(UsageService, Usage())

    async def row(user_id: UUID, columns: str) -> Any:
        async with engine.begin() as connection:
            return (
                await connection.execute(
                    text(f"SELECT {columns} FROM users WHERE id = :id"),  # noqa: S608
                    {"id": user_id},
                )
            ).one()

    async def baseline(name: str) -> object:
        return (await row(ids[name], "traffic_baseline_bytes"))[0]

    async def scenario() -> None:
        async with engine.begin() as connection:
            for name, user_id in ids.items():
                await connection.execute(
                    text(
                        "INSERT INTO users (id, email, email_normalized, password_hash, state, "
                        "device_limit, activated_at, traffic_quota_bytes, traffic_baseline_bytes, "
                        "traffic_renewal_day, traffic_renews_at) VALUES (:id, :email, :email, "
                        "'hash', :state, 3, now(), :quota, :baseline, :day, :due)"
                    ),
                    {
                        "id": user_id,
                        "email": f"{name}-{unique}@example.com",
                        "state": "disabled" if name == "disabled" else "active",
                        "quota": 50 * GB,
                        # "off" has room left; the others have spent it all.
                        "baseline": (120 if name == "off" else 100) * GB,
                        "day": None if name == "off" else 31,
                        "due": {"off": None, "not_due": now + timedelta(days=1)}.get(name, due),
                    },
                )

        # Limited anew by an admin between the reading and the lock.
        on_read[ids["changed"]] = grant_traffic_quota(
            sessions, usage, user_id=ids["changed"], quota_bytes=None
        )
        # Two passes at once, three months late: renewed once, up to today.
        await asyncio.gather(*(renew_traffic_quotas(sessions, usage, now=now) for _ in range(2)))
        assert await baseline("spent") == 150 * GB
        assert (await row(ids["spent"], "traffic_renews_at"))[0] == next_renewal(31, now)
        async with engine.begin() as connection:
            renewals = await connection.scalar(
                text(
                    "SELECT count(*) FROM audit_logs WHERE target_id = :id "
                    "AND reason_code = 'traffic_quota_renewed'"
                ),
                {"id": ids["spent"]},
            )
        assert renewals == 1
        assert await baseline("not_due") == await baseline("disabled") == 100 * GB
        assert await baseline("off") == 120 * GB
        # What the admin did in between stands, and it took the day with it.
        assert tuple(
            await row(ids["changed"], "traffic_quota_bytes, traffic_renewal_day, traffic_renews_at")
        ) == (None, None, None)

        await enforce_traffic_quotas(sessions, usage)
        assert (await row(ids["spent"], "quota_exhausted_at"))[0] is None
        assert (await row(ids["not_due"], "quota_exhausted_at"))[0] is not None

        # Measured before it renewed, so what was found no longer counts.
        stale = AccountUsage(150 * GB, 0, quota_bytes=50 * GB, baseline_bytes=100 * GB)

        class Stale:
            async def usage_for_user(self, user_id: UUID) -> AccountUsage:
                return stale if user_id == ids["spent"] else await usage.usage_for_user(user_id)

        await enforce_traffic_quotas(sessions, cast(UsageService, Stale()))
        assert (await row(ids["spent"], "quota_exhausted_at"))[0] is None

        # Switching it on starts nothing now, and needs a limit to renew.
        async def set_day(name: str, day: int | None) -> None:
            await service.set_traffic_renewal(
                user_id=ids[name], admin_id=admin_id, request_id=uuid4(), day=day
            )

        admin_id = uuid4()
        await set_day("off", 5)
        assert await baseline("off") == 120 * GB
        assert (await row(ids["off"], "traffic_renews_at"))[0] > now
        await set_day("off", None)
        assert (await row(ids["off"], "traffic_renews_at"))[0] is None
        with pytest.raises(RenewalNotSet):
            await set_day("changed", 5)

    async def main() -> None:
        try:
            await scenario()
        finally:
            await engine.dispose()

    asyncio.run(main())
