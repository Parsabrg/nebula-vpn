"""Transactional account-request submission, review, and activation lifecycle."""

import logging
from collections.abc import Callable
from dataclasses import dataclass, replace
from datetime import UTC, datetime, timedelta
from uuid import UUID, uuid4

from sqlalchemy import or_, select, update
from sqlalchemy.exc import IntegrityError, SQLAlchemyError
from sqlalchemy.ext.asyncio import AsyncSession

from nebula_api import deployment_settings
from nebula_api.access.service import give_everything
from nebula_api.accounts.email_outbox import (
    EmailOutboxRedisClient,
    EmailOutboxUnavailable,
    email_time,
    stage_email_payload,
)
from nebula_api.auth.audit import add_audit_event
from nebula_api.auth.denial_audit import first_denial
from nebula_api.auth.key_material import AuthKeyMaterial
from nebula_api.auth.opaque_tokens import OpaqueTokenError, digest_opaque_token, issue_opaque_token
from nebula_api.auth.redis_state import RateBucket, RedisAuthState
from nebula_api.db.engine import SessionFactory
from nebula_api.identity import normalize_email, normalize_username
from nebula_api.models.approval import AccountRequest, AccountRequestEvent, UserActivation
from nebula_api.models.identity import AdminUser, User
from nebula_api.models.operations import EmailDelivery
from nebula_api.models.types import AccountState, AdminState, RequestState, TokenState
from nebula_api.pairing import PairingError, PairingService
from nebula_api.passwords import hash_password_async
from nebula_api.settings import Settings

Clock = Callable[[], datetime]

_ACTIVATION_NAMESPACE = "activation"
_INVALID_EMAIL_SENTINEL = "invalid"
_NOTIFICATION_PAYLOAD_TTL_SECONDS = 7 * 24 * 3_600
_LOGGER = logging.getLogger(__name__)


_REVIEW_EMAIL_WINDOW = timedelta(minutes=10)


class AccountRequestRejected(Exception):
    """Stable denial for invalid, expired, or already-decided requests."""


class AccountRequestConflict(AccountRequestRejected):
    """The request's email or username already belongs to an account."""


class AccountRequestsClosed(Exception):
    """The deployment takes no new account requests (panel: Settings)."""


class AccountRequestRateLimited(AccountRequestRejected):
    """Generic rate denial with a bounded client retry hint."""

    def __init__(self, retry_after_seconds: int) -> None:
        super().__init__("Request was not accepted")
        self.retry_after_seconds = retry_after_seconds


class ActivationNotReissued(Exception):
    """An account that cannot be sent a fresh activation link, and why."""


@dataclass(frozen=True, slots=True)
class AccountRequestSummary:
    id: UUID
    email: str
    username: str | None
    state: RequestState
    created_at: datetime
    # Which of its email and username an existing account already has:
    # approving it would be refused, so the list says so up front.
    taken: tuple[str, ...] = ()


@dataclass(frozen=True, slots=True)
class AddedUser:
    user_id: UUID
    # Only when nothing was emailed; never stored.
    code: str | None
    expires_at: datetime


@dataclass(frozen=True, slots=True)
class _Activation:
    user_id: UUID
    token: str
    expires_at: datetime
    delivery_id: UUID | None


class AccountRequestService:
    """Own PostgreSQL account-request transitions and their append-only audit events."""

    def __init__(
        self,
        session_factory: SessionFactory,
        redis_state: RedisAuthState,
        outbox_client: EmailOutboxRedisClient,
        key_material: AuthKeyMaterial,
        settings: Settings,
        *,
        clock: Clock = lambda: datetime.now(UTC),
    ) -> None:
        self._session_factory = session_factory
        self._redis = redis_state
        self._outbox_client = outbox_client
        self._keys = key_material
        self._settings = settings
        self._denials_audited: dict[str, float] = {}
        self._clock = clock

    async def submit_request(
        self,
        *,
        email: str,
        username: str | None,
        network_prefix: str,
        request_id: UUID,
    ) -> None:
        now = self._now()
        normalized_email = _normalized_email_or_sentinel(email)
        async with self._session_factory() as session:
            if not (
                await deployment_settings.read(session, self._settings)
            ).account_requests_enabled:
                raise AccountRequestsClosed()
            await self._require_rate_limit(
                session,
                buckets=(
                    RateBucket("account-request-email", normalized_email),
                    RateBucket("account-request-network", network_prefix),
                ),
                limit=self._settings.account_request_rate_limit,
                request_id=request_id,
            )
            if normalized_email == _INVALID_EMAIL_SENTINEL:
                add_audit_event(
                    session,
                    actor_kind="anonymous",
                    actor_id=None,
                    target_kind="auth_attempt",
                    target_id=request_id,
                    event_code="account_request_changed",
                    outcome="denied",
                    request_id=request_id,
                    reason_code="invalid_email",
                )
                await session.commit()
                return
            normalized_username = normalize_username(username) if username is not None else None
            # One nobody decided in time cannot be approved any more, and while
            # it stayed pending, a new request for the address was dropped.
            await _expire_undecided(session, normalized_email, now)
            account_request_id = uuid4()
            session.add(
                AccountRequest(
                    id=account_request_id,
                    email=email,
                    email_normalized=normalized_email,
                    username=username,
                    username_normalized=normalized_username,
                    state=RequestState.PENDING,
                    expires_at=now + timedelta(days=self._settings.account_request_ttl_days),
                )
            )
            session.add(
                AccountRequestEvent(
                    id=uuid4(),
                    request_id=account_request_id,
                    from_state=None,
                    to_state=RequestState.PENDING,
                )
            )
            add_audit_event(
                session,
                actor_kind="anonymous",
                actor_id=None,
                target_kind="account_request",
                target_id=account_request_id,
                event_code="account_request_changed",
                outcome="succeeded",
                request_id=request_id,
                reason_code="submitted",
            )
            # One round of review emails per window, however many requests
            # arrive: unlimited networks times requests times admins could
            # flood the admins' inboxes and the provider's quota.
            # The panel lists every pending request either way.
            recently_told = await session.scalar(
                select(EmailDelivery.id)
                .where(
                    EmailDelivery.template_code == "account_request_review",
                    EmailDelivery.available_at > now - _REVIEW_EMAIL_WINDOW,
                )
                .limit(1)
            )
            reviewers = (
                []
                if recently_told is not None
                else (
                    await session.scalars(
                        select(AdminUser).where(AdminUser.state == AdminState.ACTIVE)
                    )
                ).all()
            )
            notification_ids: list[UUID] = []
            for admin in reviewers:
                delivery_id = uuid4()
                session.add(
                    EmailDelivery(
                        id=delivery_id,
                        deduplication_key=uuid4(),
                        template_code="account_request_review",
                        recipient_address=admin.email,
                        subject_kind="account_request",
                        subject_id=account_request_id,
                        state="pending",
                        attempt_count=0,
                        available_at=now,
                    )
                )
                notification_ids.append(delivery_id)
            try:
                await session.commit()
            except IntegrityError:
                await session.rollback()
                # A pending request for this normalized email already exists; stay
                # neutral so submission cannot be used to enumerate registered emails.
                return
        for delivery_id in notification_ids:
            await self._stage_delivery(
                delivery_id=delivery_id,
                payload={
                    "template_code": "account_request_review",
                    "account_request_id": str(account_request_id),
                    "review_url": self._settings.admin_public_url.rstrip("/") + "/requests",
                },
                ttl_seconds=_NOTIFICATION_PAYLOAD_TTL_SECONDS,
            )

    async def list_pending(self) -> list[AccountRequestSummary]:
        async with self._session_factory() as session:
            rows = (
                await session.scalars(
                    select(AccountRequest)
                    .where(
                        AccountRequest.state == RequestState.PENDING,
                        AccountRequest.expires_at > self._now(),
                    )
                    .order_by(AccountRequest.created_at)
                )
            ).all()
            if not rows:
                return []
            emails = set(
                (
                    await session.scalars(
                        select(User.email_normalized).where(
                            User.email_normalized.in_({row.email_normalized for row in rows})
                        )
                    )
                ).all()
            )
            wanted = {row.username_normalized for row in rows if row.username_normalized}
            usernames = (
                set(
                    (
                        await session.scalars(
                            select(User.username_normalized).where(
                                User.username_normalized.in_(wanted)
                            )
                        )
                    ).all()
                )
                if wanted
                else set()
            )
            return [
                replace(
                    _summary(row),
                    taken=tuple(
                        field
                        for field, clash in (
                            ("email", row.email_normalized in emails),
                            ("username", row.username_normalized in usernames),
                        )
                        if clash
                    ),
                )
                for row in rows
            ]

    async def approve(
        self,
        *,
        account_request_id: UUID,
        admin_id: UUID,
        network_prefix: str,
        request_id: UUID,
        with_access: bool = False,
    ) -> AccountRequestSummary:
        """Make the account and send its activation.

        [with_access] gives it every server and protocol in the same
        transaction; without it the account has none until one is given.
        """

        now = self._now()
        async with self._session_factory() as session:
            await self._require_rate_limit(
                session,
                buckets=(
                    RateBucket("account-review-admin", str(admin_id)),
                    RateBucket("account-review-network", network_prefix),
                ),
                limit=self._settings.account_request_review_rate_limit,
                request_id=request_id,
            )
            account_request = await session.scalar(
                select(AccountRequest)
                .where(AccountRequest.id == account_request_id)
                .with_for_update()
            )
            if account_request is None:
                raise AccountRequestRejected("Request was not accepted")
            if account_request.state is RequestState.APPROVED:
                summary = _summary(account_request)
                await session.commit()
                return summary
            if account_request.state is not RequestState.PENDING or (
                account_request.expires_at <= now
            ):
                raise AccountRequestRejected("Request was not accepted")

            taken = await _taken(session, account_request)
            if taken is not None:
                raise AccountRequestConflict(
                    f"An account with this {taken} already exists. Reject this request."
                )
            activation = await self._accept(
                session,
                account_request,
                admin_id=admin_id,
                request_id=request_id,
                now=now,
                with_access=with_access,
                send=True,
                reason="approved",
            )
            summary = _summary(account_request)
            await session.commit()
        await self._send_activation(account_request, activation)
        return summary

    async def add_user(
        self,
        *,
        email: str,
        username: str | None,
        admin_id: UUID,
        network_prefix: str,
        request_id: UUID,
        with_access: bool,
        send: bool,
    ) -> AddedUser:
        """An account nobody asked for: a request made and approved at once.

        It goes through a request because an activation always belongs to
        one. With [send] false nothing is emailed and the code comes back,
        for the administrator to pass on.
        """

        now = self._now()
        email = email.strip()
        username = username.strip() if username else None
        account_request = AccountRequest(
            id=uuid4(),
            email=email,
            email_normalized=normalize_email(email),
            username=username,
            username_normalized=normalize_username(username) if username else None,
            state=RequestState.PENDING,
            expires_at=now + timedelta(days=self._settings.account_request_ttl_days),
        )
        async with self._session_factory() as session:
            await self._require_rate_limit(
                session,
                buckets=(
                    RateBucket("account-review-admin", str(admin_id)),
                    RateBucket("account-review-network", network_prefix),
                ),
                limit=self._settings.account_request_review_rate_limit,
                request_id=request_id,
            )
            taken = await _taken(session, account_request)
            if taken is not None:
                raise AccountRequestConflict(f"An account with this {taken} already exists.")
            await _expire_undecided(session, account_request.email_normalized, now)
            session.add(account_request)
            try:
                await session.flush()
                session.add(
                    AccountRequestEvent(
                        id=uuid4(),
                        request_id=account_request.id,
                        from_state=None,
                        to_state=RequestState.PENDING,
                    )
                )
                activation = await self._accept(
                    session,
                    account_request,
                    admin_id=admin_id,
                    request_id=request_id,
                    now=now,
                    with_access=with_access,
                    send=send,
                    reason="added" if send else "added_code_shown",
                )
                await session.commit()
            except IntegrityError as error:
                # The account was looked for above, so what is in the way is a
                # request still waiting, or someone adding the same one now.
                raise AccountRequestConflict(
                    "This email is already waiting under Requests, or was just added. "
                    "Look there and under Users."
                ) from error
        await self._send_activation(account_request, activation)
        return AddedUser(
            user_id=activation.user_id,
            code=None if send else activation.token,
            expires_at=activation.expires_at,
        )

    async def _accept(
        self,
        session: AsyncSession,
        account_request: AccountRequest,
        *,
        admin_id: UUID,
        request_id: UUID,
        now: datetime,
        with_access: bool,
        send: bool,
        reason: str,
    ) -> _Activation:
        """The account of a pending request, and its activation."""

        user_id = uuid4()
        session.add(
            User(
                id=user_id,
                email=account_request.email,
                email_normalized=account_request.email_normalized,
                username=account_request.username,
                username_normalized=account_request.username_normalized,
                state=AccountState.PENDING_ACTIVATION,
                device_limit=(
                    await deployment_settings.read(session, self._settings)
                ).default_device_limit,
            )
        )
        # Flush the new user row before pointing account_requests.user_id at
        # it: there is no ORM relationship() between the two tables, so the
        # unit of work does not otherwise guarantee the insert is ordered
        # before this update, and the foreign key rejects the reverse order.
        await session.flush()
        account_request.state = RequestState.APPROVED
        account_request.decided_at = now
        account_request.reviewed_by_admin_id = admin_id
        account_request.user_id = user_id
        if with_access:
            await give_everything(
                session, user_id=user_id, admin_id=admin_id, request_id=request_id, now=now
            )

        raw_token = issue_opaque_token(self._settings.token_key_version)
        digest = digest_opaque_token(
            raw_token, self._keys.token_peppers, namespace=_ACTIVATION_NAMESPACE
        )
        activation_expires_at = now + timedelta(hours=self._settings.activation_token_ttl_hours)
        session.add(
            UserActivation(
                id=uuid4(),
                account_request_id=account_request.id,
                user_id=user_id,
                token_digest=digest.value,
                key_version=digest.key_version,
                state=TokenState.ACTIVE,
                expires_at=activation_expires_at,
            )
        )
        delivery_id = uuid4() if send else None
        if delivery_id is not None:
            session.add(
                EmailDelivery(
                    id=delivery_id,
                    deduplication_key=uuid4(),
                    template_code="user_activation",
                    recipient_address=account_request.email,
                    subject_kind="user",
                    subject_id=user_id,
                    state="pending",
                    attempt_count=0,
                    available_at=now,
                )
            )
        session.add(
            AccountRequestEvent(
                id=uuid4(),
                request_id=account_request.id,
                from_state=RequestState.PENDING,
                to_state=RequestState.APPROVED,
                actor_admin_id=admin_id,
                reason_code="approved",
            )
        )
        add_audit_event(
            session,
            actor_kind="admin",
            actor_id=admin_id,
            target_kind="account_request",
            target_id=account_request.id,
            event_code="account_request_changed",
            outcome="succeeded",
            request_id=request_id,
            reason_code=reason,
        )
        return _Activation(user_id, raw_token, activation_expires_at, delivery_id)

    async def _send_activation(
        self, account_request: AccountRequest, activation: _Activation
    ) -> None:
        if activation.delivery_id is None:
            return
        await self._stage_delivery(
            delivery_id=activation.delivery_id,
            payload={
                "template_code": "user_activation",
                "token": activation.token,
                "expires_at": email_time(activation.expires_at),
                # Both sign-in identifiers, so the activation email can tell
                # the recipient which account this is and what to sign in as.
                # A username is optional on a request, so this can be empty --
                # the template drops the line rather than printing a blank.
                "username": account_request.username or "",
                "email": account_request.email,
            },
            ttl_seconds=self._settings.activation_token_ttl_hours * 3_600,
        )

    async def reissue_activation(self, *, email: str, admin_id: UUID | None = None) -> datetime:
        """Send a fresh activation link to an account that never activated.

        An activation token lasts a day. Miss it -- the mail lands in spam, the
        phone is off, the person is travelling -- and the account is stranded:
        it exists, it is approved, and there is no way in. Until this existed
        the only remedy was an INSERT by somebody with database access, which
        is not a remedy an operator has.

        Any activation still outstanding is consumed first, so the link in the
        older mail stops working the moment a newer one is sent. Two live
        links to one account is the kind of thing that is fine until the first
        one leaks.

        Returns when the new link expires. The token itself is not returned:
        it goes to the address on the account (see `show_activation`).
        """

        _, expires_at = await self._renew_activation(email=email, admin_id=admin_id, send=True)
        return expires_at

    async def show_activation(self, *, email: str, admin_id: UUID) -> tuple[str, datetime]:
        """A fresh activation code for the administrator to pass on.

        For a deployment without a mail service, or a mail that never came.
        Nothing is sent, and any earlier code stops working, as above.
        """

        return await self._renew_activation(email=email, admin_id=admin_id, send=False)

    async def _renew_activation(
        self, *, email: str, admin_id: UUID | None, send: bool
    ) -> tuple[str, datetime]:
        now = self._now()
        async with self._session_factory() as session:
            user = await session.scalar(select(User).where(User.email == email))
            if user is None:
                raise ActivationNotReissued(f"no account exists for {email}")
            if user.state is not AccountState.PENDING_ACTIVATION:
                # Deliberately specific. "Already active" and "never existed"
                # send an operator to completely different places, and a
                # single vague refusal would make them check the wrong one.
                raise ActivationNotReissued(
                    f"{email} is {user.state.value}, so it has nothing to activate"
                )

            # The activation is still for the request that was approved; it
            # is only being sent again. `user_activations.account_request_id`
            # is NOT NULL behind a composite foreign key on
            # (account_request_id, user_id), so there is no such thing as an
            # activation belonging to nobody's request -- and inventing one
            # here would fail at the database rather than at this check.
            account_request = await session.scalar(
                select(AccountRequest).where(AccountRequest.user_id == user.id)
            )
            if account_request is None:
                raise ActivationNotReissued(
                    f"{email} has no account request to re-send; it was not "
                    "created through the approval flow"
                )

            # Spend what is outstanding before minting more.
            #
            # Also required rather than merely tidy: a partial unique index
            # allows one active activation per user, so inserting a second
            # without retiring the first violates it.
            await session.execute(
                update(UserActivation)
                .where(
                    UserActivation.user_id == user.id,
                    UserActivation.state == TokenState.ACTIVE,
                )
                .values(state=TokenState.CONSUMED, consumed_at=now)
            )

            raw_token = issue_opaque_token(self._settings.token_key_version)
            digest = digest_opaque_token(
                raw_token, self._keys.token_peppers, namespace=_ACTIVATION_NAMESPACE
            )
            expires_at = now + timedelta(hours=self._settings.activation_token_ttl_hours)
            session.add(
                UserActivation(
                    id=uuid4(),
                    account_request_id=account_request.id,
                    user_id=user.id,
                    token_digest=digest.value,
                    key_version=digest.key_version,
                    state=TokenState.ACTIVE,
                    expires_at=expires_at,
                )
            )
            delivery_id = uuid4()
            if send:
                session.add(
                    EmailDelivery(
                        id=delivery_id,
                        deduplication_key=uuid4(),
                        template_code="user_activation",
                        recipient_address=user.email,
                        subject_kind="user",
                        subject_id=user.id,
                        state="pending",
                        attempt_count=0,
                        available_at=now,
                    )
                )
            # The same event the approval records, because it is the same
            # thing happening again: that request's activation link being
            # sent. `actor_kind` and `event_code` are both closed vocabularies
            # in the schema, so the detail that this one came from an operator
            # at a shell rather than from the approval goes in `reason_code`,
            # which is format-checked rather than enumerated. `bootstrap` is
            # what every other command run on the host already records itself
            # as.
            # The panel names the admin; the CLI has no one to name.
            if admin_id is not None:
                add_audit_event(
                    session,
                    actor_kind="admin",
                    actor_id=admin_id,
                    target_kind="account_request",
                    target_id=account_request.id,
                    event_code="account_request_changed",
                    outcome="succeeded",
                    request_id=uuid4(),
                    reason_code="activation_reissued" if send else "activation_shown",
                )
            else:
                add_audit_event(
                    session,
                    actor_kind="bootstrap",
                    actor_id=None,
                    target_kind="account_request",
                    target_id=account_request.id,
                    event_code="account_request_changed",
                    outcome="succeeded",
                    request_id=uuid4(),
                    reason_code="activation_reissued",
                )
            username = user.username
            recipient = user.email
            await session.commit()

        if not send:
            return raw_token, expires_at
        await self._stage_delivery(
            delivery_id=delivery_id,
            payload={
                "template_code": "user_activation",
                "token": raw_token,
                "expires_at": email_time(expires_at),
                "username": username or "",
                "email": recipient,
            },
            ttl_seconds=self._settings.activation_token_ttl_hours * 3_600,
        )
        return raw_token, expires_at

    async def reject(
        self,
        *,
        account_request_id: UUID,
        admin_id: UUID,
        reason: str | None,
        network_prefix: str,
        request_id: UUID,
    ) -> AccountRequestSummary:
        now = self._now()
        async with self._session_factory() as session:
            await self._require_rate_limit(
                session,
                buckets=(
                    RateBucket("account-review-admin", str(admin_id)),
                    RateBucket("account-review-network", network_prefix),
                ),
                limit=self._settings.account_request_review_rate_limit,
                request_id=request_id,
            )
            account_request = await session.scalar(
                select(AccountRequest)
                .where(AccountRequest.id == account_request_id)
                .with_for_update()
            )
            if account_request is None:
                raise AccountRequestRejected("Request was not accepted")
            if account_request.state is RequestState.REJECTED:
                summary = _summary(account_request)
                await session.commit()
                return summary
            if account_request.state is not RequestState.PENDING:
                raise AccountRequestRejected("Request was not accepted")

            account_request.state = RequestState.REJECTED
            account_request.decided_at = now
            account_request.reviewed_by_admin_id = admin_id
            session.add(
                AccountRequestEvent(
                    id=uuid4(),
                    request_id=account_request.id,
                    from_state=RequestState.PENDING,
                    to_state=RequestState.REJECTED,
                    actor_admin_id=admin_id,
                    reason_code=reason,
                )
            )
            delivery_id = uuid4()
            session.add(
                EmailDelivery(
                    id=delivery_id,
                    deduplication_key=uuid4(),
                    template_code="request_rejected",
                    recipient_address=account_request.email,
                    subject_kind="account_request",
                    subject_id=account_request.id,
                    state="pending",
                    attempt_count=0,
                    available_at=now,
                )
            )
            add_audit_event(
                session,
                actor_kind="admin",
                actor_id=admin_id,
                target_kind="account_request",
                target_id=account_request.id,
                event_code="account_request_changed",
                outcome="succeeded",
                request_id=request_id,
                reason_code="rejected",
            )
            summary = _summary(account_request)
            await session.commit()
        await self._stage_delivery(
            delivery_id=delivery_id,
            payload={"template_code": "request_rejected"},
            ttl_seconds=_NOTIFICATION_PAYLOAD_TTL_SECONDS,
        )
        return summary

    async def confirm_activation(
        self,
        *,
        raw_token: str,
        new_password: str,
        network_prefix: str,
        request_id: UUID,
    ) -> None:
        await self._require_rate_limit_without_session(
            buckets=(
                RateBucket("activation-token", raw_token),
                RateBucket("activation-confirm-network", network_prefix),
            ),
            limit=self._settings.account_request_rate_limit,
        )
        now = self._now()
        new_hash = await hash_password_async(new_password)
        try:
            digest = digest_opaque_token(
                raw_token, self._keys.token_peppers, namespace=_ACTIVATION_NAMESPACE
            )
        except (OpaqueTokenError, ValueError):
            raise AccountRequestRejected("Request was not accepted") from None
        async with self._session_factory() as session:
            activation = await session.scalar(
                select(UserActivation)
                .where(
                    UserActivation.key_version == digest.key_version,
                    UserActivation.token_digest == digest.value,
                )
                .with_for_update()
            )
            if (
                activation is None
                or activation.state is not TokenState.ACTIVE
                or activation.expires_at <= now
            ):
                raise AccountRequestRejected("Request was not accepted")
            user = await session.scalar(
                select(User).where(User.id == activation.user_id).with_for_update()
            )
            if user is None or user.state is not AccountState.PENDING_ACTIVATION:
                raise AccountRequestRejected("Request was not accepted")
            user.password_hash = new_hash
            user.state = AccountState.ACTIVE
            user.activated_at = now
            activation.state = TokenState.CONSUMED
            activation.consumed_at = now
            await session.execute(
                update(UserActivation)
                .where(
                    UserActivation.user_id == user.id,
                    UserActivation.id != activation.id,
                    UserActivation.state == TokenState.ACTIVE,
                )
                .values(state=TokenState.REVOKED, revoked_at=now)
            )
            add_audit_event(
                session,
                actor_kind="user",
                actor_id=user.id,
                target_kind="user",
                target_id=user.id,
                event_code="identity_state_changed",
                outcome="succeeded",
                request_id=request_id,
                reason_code="activated",
            )
            await session.commit()

    async def _page_url(self) -> str:
        """The pairing page, where an account can be activated without the app.
        Empty for a server with its own certificate: no browser trusts it."""

        try:
            record = await PairingService(self._session_factory, self._settings).record()
        except (PairingError, SQLAlchemyError):
            # The account is approved already; its mail goes out without this.
            return ""
        return "" if record.trust else record.link()

    async def _stage_delivery(
        self,
        *,
        delivery_id: UUID,
        payload: dict[str, str],
        ttl_seconds: int,
    ) -> None:
        if payload.get("template_code") == "user_activation":
            payload = {**payload, "page_url": await self._page_url()}
        try:
            await stage_email_payload(
                self._outbox_client,
                delivery_id=delivery_id,
                payload=payload,
                ttl_seconds=ttl_seconds,
            )
        except EmailOutboxUnavailable:
            # The durable EmailDelivery row already committed; the worker will
            # find no staged payload, mark the row failed, and this is visible
            # for operational retry rather than aborting an otherwise-successful
            # request decision.
            _LOGGER.warning(
                "Email outbox payload could not be staged",
                extra={"delivery_id": str(delivery_id)},
            )

    async def _require_rate_limit(
        self,
        session: AsyncSession,
        *,
        buckets: tuple[RateBucket, ...],
        limit: int,
        request_id: UUID,
    ) -> None:
        if await self._redis.rate_limit(
            buckets,
            limit=limit,
            window_seconds=self._settings.auth_rate_window_seconds,
        ):
            return
        if first_denial(self._denials_audited, buckets, self._settings.auth_rate_window_seconds):
            add_audit_event(
                session,
                actor_kind="anonymous",
                actor_id=None,
                target_kind="auth_attempt",
                target_id=request_id,
                event_code="auth_rate_limited",
                outcome="denied",
                request_id=request_id,
                reason_code="rate_limited",
            )
            await session.commit()
        raise AccountRequestRateLimited(self._settings.auth_rate_window_seconds)

    async def _require_rate_limit_without_session(
        self, *, buckets: tuple[RateBucket, ...], limit: int
    ) -> None:
        if not await self._redis.rate_limit(
            buckets,
            limit=limit,
            window_seconds=self._settings.auth_rate_window_seconds,
        ):
            raise AccountRequestRateLimited(self._settings.auth_rate_window_seconds)

    def _now(self) -> datetime:
        value = self._clock()
        if value.tzinfo is None or value.utcoffset() is None:
            raise ValueError("account-request clock must be timezone aware")
        return value.astimezone(UTC)


async def _expire_undecided(session: AsyncSession, email_normalized: str, now: datetime) -> None:
    await session.execute(
        update(AccountRequest)
        .where(
            AccountRequest.email_normalized == email_normalized,
            AccountRequest.state == RequestState.PENDING,
            AccountRequest.expires_at <= now,
        )
        .values(state=RequestState.EXPIRED)
    )


async def _taken(session: AsyncSession, account_request: AccountRequest) -> str | None:
    """Which of the request's email and username an account already has.

    Checked rather than left to the unique constraints: their IntegrityError
    was a 500, and the admin saw "session ended".
    """

    clash = [User.email_normalized == account_request.email_normalized]
    if account_request.username_normalized is not None:
        clash.append(User.username_normalized == account_request.username_normalized)
    existing = await session.scalar(select(User).where(or_(*clash)).limit(1))
    if existing is None:
        return None
    same_email = existing.email_normalized == account_request.email_normalized
    return "email" if same_email else "username"


def _summary(row: AccountRequest) -> AccountRequestSummary:
    return AccountRequestSummary(
        id=row.id,
        email=row.email,
        username=row.username,
        state=row.state,
        created_at=row.created_at,
    )


def _normalized_email_or_sentinel(value: str) -> str:
    try:
        return normalize_email(value)
    except ValueError:
        return _INVALID_EMAIL_SENTINEL
