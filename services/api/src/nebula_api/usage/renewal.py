"""Starting an account's allowance again on its day of the month.

The same move as a grant by hand: the baseline goes to today's lifetime
total, the size of the allowance stays, and no counter is reset. It happens
at 00:00 UTC, on the last day of a month that is too short.

Runs with every usage pass, after the poll and before allowances are
enforced, so an account that is due is not cut off first. The date that is
due is kept on the account and moves past today when it is done: running
twice renews once, and so does being off for three months.

Traffic a server has not reported yet when the allowance renews counts
towards the new one, as it does after a grant by hand. Waiting for that
server instead would keep people cut off for as long as it is away.
"""

from calendar import monthrange
from datetime import UTC, datetime
from uuid import UUID, uuid4

from sqlalchemy import select

from nebula_api.auth.audit import add_audit_event
from nebula_api.db.engine import SessionFactory
from nebula_api.models.identity import User
from nebula_api.models.types import AccountState
from nebula_api.usage.service import UsageService


def next_renewal(day: int, after: datetime) -> datetime:
    """The first 00:00 UTC on [day] that is later than [after].

    Always from the chosen day and never from the date before it, or a 31st
    would be a 28th for good once it had been through February.
    """

    after = after.astimezone(UTC)
    year, month = after.year, after.month
    while True:
        due = datetime(year, month, min(day, monthrange(year, month)[1]), tzinfo=UTC)
        if due > after:
            return due
        year, month = (year + 1, 1) if month == 12 else (year, month + 1)


async def renew_traffic_quotas(
    session_factory: SessionFactory, usage: UsageService, *, now: datetime
) -> int:
    """Renew every allowance that is due; how many there were."""

    is_due = (User.traffic_renews_at <= now, User.state == AccountState.ACTIVE)
    async with session_factory() as session:
        due: list[UUID] = list((await session.scalars(select(User.id).where(*is_due))).all())

    renewed = 0
    for user_id in due:
        # Outside the lock, as for a grant.
        lifetime = (await usage.usage_for_user(user_id)).lifetime_bytes
        async with session_factory() as session:
            # Asked again under the lock: another pass may have renewed it, or
            # an admin changed it, since.
            user = await session.scalar(
                select(User).where(User.id == user_id, *is_due).with_for_update()
            )
            if user is None or user.traffic_renewal_day is None:
                continue
            user.traffic_baseline_bytes = lifetime
            user.quota_exhausted_at = None
            user.traffic_renews_at = next_renewal(user.traffic_renewal_day, now)
            add_audit_event(
                session,
                actor_kind="system",
                actor_id=None,
                target_kind="user",
                target_id=user_id,
                event_code="identity_state_changed",
                outcome="succeeded",
                request_id=uuid4(),
                reason_code="traffic_quota_renewed",
            )
            await session.commit()
        renewed += 1
    return renewed
