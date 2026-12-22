"""Deleting an account, strictly: shared by the person's own request and an admin's."""

import logging
from datetime import datetime
from uuid import UUID, uuid4

from sqlalchemy import and_, delete, exists, func, or_, select, update
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession

from nebula_api.db.engine import SessionFactory
from nebula_api.models.approval import (
    AccountRequest,
    AccountRequestEvent,
    PasswordResetToken,
    UserActivation,
)
from nebula_api.models.identity import Device, RefreshToken, User, UserSession
from nebula_api.models.operations import EmailDelivery
from nebula_api.models.provisioning import DeviceProtocolCredential, WireGuardPeer, XrayClient
from nebula_api.models.topology import UserProtocolPermission, UserServerAssignment
from nebula_api.models.types import AccountState, LifecycleState, ProvisioningState
from nebula_api.provisioning.revocation import revoke_device_credentials

_LOGGER = logging.getLogger(__name__)

# What an erased account's address becomes; the panel and the audit log know
# one by it.
ERASED_DOMAIN = "@deleted.invalid"


async def erase_account(
    session: AsyncSession,
    user: User,
    *,
    now: datetime,
) -> None:
    """Leave nothing that names the person; the caller audits and commits.

    Removed: email, username and password; device names and hardware
    hashes; every session, token, activation and reset link; the account
    request and its history; every email queued for or sent to the
    address; permissions and server assignments. Every VPN credential goes
    to REVOKING, which reconciliation removes from each server. Once every
    server has confirmed that, `remove_erased_accounts` deletes the account,
    its devices and its credentials too.

    Kept, under the account's random id and nothing else: audit rows and
    traffic totals. The deletion's own audit row (written by the caller,
    with reason_code account_deleted) names no address.
    Backups still hold the old data until they age out (30 days).
    """

    address = user.email_normalized
    devices = (await session.scalars(select(Device).where(Device.user_id == user.id))).all()
    for device in devices:
        if device.state != LifecycleState.REVOKED:
            device.state = LifecycleState.REVOKED
            device.revoked_at = now
        await revoke_device_credentials(session, device.id, now)
        # Kept as rows until every server has confirmed the credentials gone.
        device.name = "deleted"
        device.hardware_hash = None
        device.hardware_key_version = None
        device.updated_at = now

    session_ids = select(UserSession.id).where(UserSession.user_id == user.id)
    await session.execute(delete(RefreshToken).where(RefreshToken.session_id.in_(session_ids)))
    await session.execute(delete(UserSession).where(UserSession.user_id == user.id))
    await session.execute(delete(UserActivation).where(UserActivation.user_id == user.id))
    await session.execute(delete(PasswordResetToken).where(PasswordResetToken.user_id == user.id))
    requests = select(AccountRequest.id).where(
        or_(AccountRequest.user_id == user.id, AccountRequest.email_normalized == address)
    )
    await session.execute(
        delete(AccountRequestEvent).where(AccountRequestEvent.request_id.in_(requests))
    )
    await session.execute(
        delete(AccountRequest).where(
            or_(AccountRequest.user_id == user.id, AccountRequest.email_normalized == address)
        )
    )
    await session.execute(
        delete(EmailDelivery).where(
            or_(
                func.lower(EmailDelivery.recipient_address) == address,
                and_(EmailDelivery.subject_kind == "user", EmailDelivery.subject_id == user.id),
            )
        )
    )
    await session.execute(
        delete(UserProtocolPermission).where(UserProtocolPermission.user_id == user.id)
    )
    await session.execute(
        delete(UserServerAssignment).where(UserServerAssignment.user_id == user.id)
    )

    # Random, so it says nothing about the address it replaces.
    placeholder = f"deleted-{uuid4().hex}{ERASED_DOMAIN}"
    user.email = placeholder
    user.email_normalized = placeholder
    user.username = None
    user.username_normalized = None
    user.password_hash = None
    user.state = AccountState.DISABLED
    user.disabled_at = now


async def remove_erased_accounts(session_factory: SessionFactory, *, now: datetime) -> int:
    """Delete erased accounts whose every VPN credential is off its server.

    Until a server has confirmed a removal (REVOKED), the rows are the only
    record that the credential may still work there, so an account waits as
    long as any of its servers is out of reach.

    The audit log and the traffic totals name an account or credential by id
    or digest, not by foreign key, and stay as they are.
    """

    erased = User.email_normalized.endswith(ERASED_DOMAIN, autoescape=True)
    async with session_factory() as session:
        # A failed attempt says nothing certain about what the server holds
        # and no sweep looks at it again: ask for its removal as well.
        for model in (WireGuardPeer, XrayClient):
            await session.execute(
                update(model)
                .where(
                    model.state == ProvisioningState.FAILED.value,
                    model.device_id.in_(
                        select(Device.id).join(User, Device.user_id == User.id).where(erased)
                    ),
                )
                .values(state=ProvisioningState.REVOKING.value, updated_at=now)
                .execution_options(synchronize_session=False)
            )
        await session.commit()
        user_ids = (
            await session.scalars(
                select(User.id).where(
                    erased,
                    *(
                        ~exists().where(
                            model.device_id == Device.id,
                            Device.user_id == User.id,
                            model.state != ProvisioningState.REVOKED.value,
                        )
                        for model in (WireGuardPeer, XrayClient)
                    ),
                )
            )
        ).all()

    removed = 0
    for user_id in user_ids:
        try:
            await _remove_account(session_factory, user_id)
        except IntegrityError:
            # Something still points at it. The row stays, and one account
            # must not stop the usage pass this runs in.
            _LOGGER.exception("erased account %s could not be removed", user_id)
        else:
            removed += 1
    return removed


async def _remove_account(session_factory: SessionFactory, user_id: UUID) -> None:
    devices = select(Device.id).where(Device.user_id == user_id)
    async with session_factory() as session:
        for statement in (
            delete(WireGuardPeer).where(WireGuardPeer.device_id.in_(devices)),
            delete(XrayClient).where(XrayClient.device_id.in_(devices)),
            delete(DeviceProtocolCredential).where(DeviceProtocolCredential.device_id.in_(devices)),
            delete(Device).where(Device.user_id == user_id),
            delete(User).where(User.id == user_id),
        ):
            await session.execute(statement.execution_options(synchronize_session=False))
        await session.commit()
