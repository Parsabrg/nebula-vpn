"""Session and refresh-token revocation shared by user- and admin-initiated flows.

Extracted from `UserAuthService` (which owns self-service revocation) so the
admin-facing user-management service can cascade a device/session revocation
identically rather than re-implementing this security-sensitive logic.
"""

from datetime import datetime
from uuid import UUID

from sqlalchemy import select, update
from sqlalchemy.ext.asyncio import AsyncSession

from nebula_api.models.identity import Device, RefreshToken, UserSession
from nebula_api.models.types import DevicePlatform, LifecycleState, TokenState
from nebula_api.provisioning.revocation import revoke_device_credentials


async def revoke_active_device_sessions(
    session: AsyncSession, device_id: UUID, *, now: datetime
) -> None:
    session_ids = list(
        (
            await session.scalars(
                select(UserSession.id)
                .where(
                    UserSession.device_id == device_id,
                    UserSession.state == LifecycleState.ACTIVE,
                )
                .with_for_update()
            )
        ).all()
    )
    if not session_ids:
        return
    await session.execute(
        update(UserSession)
        .where(UserSession.id.in_(session_ids))
        .values(state=LifecycleState.REVOKED, revoked_at=now)
    )
    await session.execute(
        update(RefreshToken)
        .where(
            RefreshToken.session_id.in_(session_ids),
            RefreshToken.state == TokenState.ACTIVE,
        )
        .values(state=TokenState.REVOKED, revoked_at=now)
    )


async def revoke_session(
    session: AsyncSession, user_session: UserSession, *, now: datetime
) -> None:
    """End one session, and with it the device's VPN credentials.

    Without the second half a signed-out device kept a working tunnel. A
    device signed in again since keeps its credentials: they belong to the
    newer session.
    """

    if user_session.state is LifecycleState.ACTIVE:
        user_session.state = LifecycleState.REVOKED
        user_session.revoked_at = now
    await session.execute(
        update(RefreshToken)
        .where(
            RefreshToken.session_id == user_session.id,
            RefreshToken.state == TokenState.ACTIVE,
        )
        .values(state=TokenState.REVOKED, revoked_at=now)
    )
    newer = await session.scalar(
        select(UserSession.id)
        .where(
            UserSession.device_id == user_session.device_id,
            UserSession.id != user_session.id,
            UserSession.state == LifecycleState.ACTIVE,
        )
        .limit(1)
    )
    if newer is None:
        await revoke_device_credentials(session, user_session.device_id, now)


async def revoke_all_user_sessions(
    session: AsyncSession,
    user_id: UUID,
    *,
    now: datetime,
    keep_device_id: UUID | None = None,
) -> None:
    """End every session of the account, and the VPN credentials of every
    device that ever signed in -- one whose session had already run out can
    still hold a working key. `keep_device_id` stays signed in and connected.

    A subscription link's device never signs in, so it is not touched: a new
    password ends it (end_access_for_new_password).
    """

    rows = (
        await session.scalars(
            select(UserSession).where(UserSession.user_id == user_id).with_for_update()
        )
    ).all()
    ended = [row for row in rows if row.device_id != keep_device_id]
    if not ended:
        return
    session_ids = [row.id for row in ended]
    await session.execute(
        update(UserSession)
        .where(
            UserSession.id.in_(session_ids),
            UserSession.state == LifecycleState.ACTIVE,
        )
        .values(state=LifecycleState.REVOKED, revoked_at=now)
    )
    await session.execute(
        update(RefreshToken)
        .where(
            RefreshToken.session_id.in_(session_ids),
            RefreshToken.state == TokenState.ACTIVE,
        )
        .values(state=TokenState.REVOKED, revoked_at=now)
    )
    # One order everywhere, so two of these at once cannot deadlock.
    for device_id in sorted({row.device_id for row in ended}):
        await revoke_device_credentials(session, device_id, now)


async def end_subscription_link(session: AsyncSession, user_id: UUID, *, now: datetime) -> None:
    """End the account's link for other apps, and the keys it handed out. The
    caller holds the user's row, so a link being made at once is not missed."""

    links = await session.scalars(
        select(Device).where(
            Device.user_id == user_id,
            Device.platform == DevicePlatform.IOS,
            Device.state == LifecycleState.ACTIVE,
        )
    )
    for device in links.all():
        device.state = LifecycleState.REVOKED
        device.revoked_at = now
        device.updated_at = now
        await revoke_device_credentials(session, device.id, now)
    await session.flush()


async def end_access_for_new_password(
    session: AsyncSession,
    user_id: UUID,
    *,
    now: datetime,
    keep_device_id: UUID | None = None,
) -> None:
    """Everything someone with the old password could have set up: every other
    session, and the link for other apps."""

    await revoke_all_user_sessions(session, user_id, now=now, keep_device_id=keep_device_id)
    await end_subscription_link(session, user_id, now=now)
