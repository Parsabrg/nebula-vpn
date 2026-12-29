"""Turn resettable counters into totals that only go up.

Every source the agent reads reports a counter since that process started, and
every one of them resets: Xray and Hysteria on restart, WireGuard when a peer
is removed and re-added. This service is the only place that knows how to
survive that, and it does it by remembering the last raw reading alongside the
running total.

The rule, per server, credential and direction:

    reading >= last_reading   ->  a normal interval; add the difference
    reading <  last_reading   ->  the source restarted; add the whole reading

The second case alone loses traffic twice over. Bytes served between the last
reading and a restart are gone, and a counter that climbs past its old last
reading before anyone looks again is taken for a normal interval, so the old
reading is subtracted from bytes that were all new. On a server where every
connect and disconnect restarts Xray, that was most of the traffic.

So the changes that restart a process are bracketed (see `usage.counters`): the
counters are recorded just before, and a counter that is gone just after has
its last reading set back to zero with `forget_readings`. What is still lost
is a restart nobody asked for -- a crash, a reboot, an agent upgrade -- which
the periodic poll bounds and cannot close. The totals are accumulated, not
exact, and it is worth saying so.

Readings can overlap, so each carries when it was asked for and a row ignores
one older than its own last reading. Without that, a poll that read a process
just before a restart and was recorded just after would count it twice.
"""

import hashlib
import logging
from collections import defaultdict
from collections.abc import Mapping
from dataclasses import dataclass
from datetime import datetime, timedelta
from itertools import batched, groupby
from operator import itemgetter
from uuid import UUID, uuid4

from sqlalchemy import ColumnElement, func, select, tuple_, update
from sqlalchemy.dialects.postgresql import insert as postgres_insert
from sqlalchemy.ext.asyncio import AsyncSession

from nebula_api.auth.key_material import AuthKeyMaterial
from nebula_api.db.engine import SessionFactory
from nebula_api.models.identity import Device, User
from nebula_api.models.provisioning import (
    DeviceProtocolCredential,
    WireGuardPeer,
    XrayClient,
)
from nebula_api.models.topology import VPNServer
from nebula_api.models.types import (
    RUNNING_SERVER_STATES,
    AccountState,
    LifecycleState,
    ProvisioningState,
)
from nebula_api.models.usage import CredentialUsage
from nebula_api.provisioning.xray_credentials import (
    EncryptedXrayCredential,
    decrypt_xray_credential,
)
from nebula_api.usage.daily import DailyTraffic

_LOGGER = logging.getLogger(__name__)


def usage_digest(identity: str) -> str:
    """The stable, non-secret handle for a credential's counters.

    For VLESS and Hysteria2 the identity the serving process reports *is* the
    credential -- the same UUID the schema goes to the trouble of storing
    encrypted. Writing it into a usage table would put that secret in a
    second, unencrypted place and quietly undo that decision, so the agent
    hashes before reporting and only digests are stored.

    WireGuard public keys are not secret and would not need this, but they go
    through the same function anyway: one rule is easier to keep than two, and
    a mixed table would invite the wrong one.
    """

    return hashlib.sha256(identity.encode()).hexdigest()


# Whose counter: the server's agent address, the source, the credential.
CounterKey = tuple[str, str, str]


@dataclass(frozen=True, slots=True)
class UsageSample:
    # Where it was read. A device keeps one WireGuard key on every server, so
    # the key alone does not say which counter this is.
    agent_host: str
    protocol: str
    identity: str
    rx_bytes: int
    tx_bytes: int
    # The agent's clock: when the source was read.
    sampled_at: datetime
    # The control plane's clock: when it asked. What readings of one row are
    # ordered by, because every one of them was asked for by this deployment.
    collected_at: datetime

    @property
    def key(self) -> CounterKey:
        return (self.agent_host, self.protocol, self.identity)


@dataclass(frozen=True, slots=True)
class AccountUsage:
    """What one account has transferred on its current allowance.

    `rx_bytes` and `tx_bytes` are lifetime figures, and `baseline_bytes` is
    where the current allowance started. Everything a caller cares about is
    the difference, because an allowance can be granted more than once: the
    per-credential totals go on accumulating and stay auditable, while what
    the account has "used" begins again at each grant.
    """

    rx_bytes: int
    tx_bytes: int
    quota_bytes: int | None
    baseline_bytes: int = 0
    exhausted_at: datetime | None = None
    renewal_day: int | None = None
    renews_at: datetime | None = None

    @property
    def lifetime_bytes(self) -> int:
        """Everything this account has ever transferred, across every
        allowance it has held."""

        return self.rx_bytes + self.tx_bytes

    @property
    def total_bytes(self) -> int:
        """What has been used on the current allowance.

        Clamped at zero. A baseline above the lifetime total means the
        counters moved backwards underneath a grant -- a credential deleted,
        say -- and a negative "used" would render as a bar drawn the wrong
        way round rather than as the accounting oddity it is.
        """

        return max(self.lifetime_bytes - self.baseline_bytes, 0)

    @property
    def remaining_bytes(self) -> int | None:
        """None when unmetered. Never negative -- an over-quota account has
        nothing left rather than a negative allowance, which is what a
        progress bar and a "GB left" label both need."""

        if self.quota_bytes is None:
            return None
        return max(self.quota_bytes - self.total_bytes, 0)

    @property
    def is_exhausted(self) -> bool:
        """Whether the allowance is spent.

        Unmetered is never exhausted, however much has been transferred. An
        allowance of exactly zero is exhausted immediately, which is the
        point of being able to set one.
        """

        if self.quota_bytes is None:
            return False
        return self.total_bytes >= self.quota_bytes


class UsageLedger:
    """Writes the running totals. Needs no keys, because it never has to
    work out whose a credential is -- which is why the agent client that
    records around a change can be handed one before any key is loaded."""

    def __init__(self, session_factory: SessionFactory, *, daily_traffic: bool = False) -> None:
        """[daily_traffic]: whether to keep daily totals per server while no
        administrator has said (`Settings.daily_traffic`)."""

        self._session_factory = session_factory
        self._daily_traffic = daily_traffic

    async def record(
        self, samples: list[UsageSample], *, read: Mapping[str, datetime] | None = None
    ) -> int:
        """Fold a poll's samples into the running totals.

        Returns the number of credentials whose totals moved, which is what a
        caller wants for a log line: "polled 12, 3 active" says more than a
        count of rows written.

        [read]: when each server that answered was asked, by agent address. One
        whose counters list nobody has no samples to say so.
        """

        if not samples and not read:
            return 0

        moved = 0
        daily = DailyTraffic()
        daily.seen(read or {})
        async with self._session_factory() as session:
            rows = await _locked_rows(session, {sample.key for sample in samples}, create=True)
            for sample in samples:
                row = rows.get(sample.key)
                if row is None:
                    continue
                # A counter never read before may hold weeks of traffic, and
                # none of it can be said to be today's.
                first = row.last_collected_at is None
                before = (row.rx_bytes, row.tx_bytes)
                if not _fold(row, sample):
                    continue
                moved += 1
                if not first:
                    daily.add(
                        sample.agent_host,
                        sample.collected_at,
                        row.rx_bytes - before[0],
                        row.tx_bytes - before[1],
                    )
            await session.flush()
            await daily.save(session, default_on=self._daily_traffic)
            await session.commit()
        return moved

    async def forget_readings(self, gone: list[CounterKey], *, collected_at: datetime) -> int:
        """Set these credentials' last readings back to zero.

        For counters a read at `collected_at` no longer found: the process
        serving them restarted, or the peer was removed. Their totals are
        untouched -- whatever they had counted was recorded before the change
        -- but a counter that reappears starts from zero, and without this the
        ordinary rule would subtract the old reading from it for as long as it
        stayed above that figure.

        A credential with no row has no reading to forget and gets none.
        Returns the number of rows changed.
        """

        if not gone:
            return 0

        forgotten = 0
        async with self._session_factory() as session:
            for row in (await _locked_rows(session, set(gone))).values():
                if _older(collected_at, row.last_collected_at):
                    continue
                row.last_rx_reading = 0
                row.last_tx_reading = 0
                row.last_collected_at = collected_at
                forgotten += 1
            await session.commit()
        return forgotten


@dataclass(frozen=True, slots=True)
class DeviceActivity:
    tunnel_active_at: datetime | None = None
    tunnel_checked_at: datetime | None = None


# Usage counters are read every 15 s; two missed reads is still "now".
FRESH = timedelta(minutes=2)

# One statement may have 32,767 parameters.
_PARAMETERS = 10_000


@dataclass(frozen=True, slots=True)
class UserUsage:
    """One account's line in the list of users."""

    traffic: AccountUsage
    last_used_at: datetime | None = None
    # A server this account has been on was not read lately, so not seeing
    # it online there means nothing.
    unread: bool = False


class UsageService(UsageLedger):
    def __init__(
        self,
        session_factory: SessionFactory,
        key_material: AuthKeyMaterial,
        *,
        daily_traffic: bool = False,
    ) -> None:
        super().__init__(session_factory, daily_traffic=daily_traffic)
        self._key_material = key_material

    async def usage_for_user(self, user_id: UUID) -> AccountUsage:
        """Every credential this user's devices hold, plus their allowance.

        Counts credentials belonging to revoked devices too. The bytes were
        transferred by this account and a quota that forgets them when a
        device is revoked would be a quota anyone could reset at will.
        """

        async with self._session_factory() as session:
            user = await session.scalar(select(User).where(User.id == user_id))
            if user is None:
                return AccountUsage(rx_bytes=0, tx_bytes=0, quota_bytes=None)

            device_ids = list(
                (await session.scalars(select(Device.id).where(Device.user_id == user_id))).all()
            )
            digests = [
                digest
                for _device, digest in await _digests_for_devices(
                    session, device_ids, self._key_material
                )
            ]

            rx_total = 0
            tx_total = 0
            if digests:
                rows = (
                    await session.scalars(
                        select(CredentialUsage).where(CredentialUsage.identity.in_(digests))
                    )
                ).all()
                rx_total = sum(row.rx_bytes for row in rows)
                tx_total = sum(row.tx_bytes for row in rows)

        return AccountUsage(
            rx_bytes=rx_total,
            tx_bytes=tx_total,
            quota_bytes=user.traffic_quota_bytes,
            baseline_bytes=user.traffic_baseline_bytes,
            exhausted_at=user.quota_exhausted_at,
            renewal_day=user.traffic_renewal_day,
            renews_at=user.traffic_renews_at,
        )

    async def usage_for_users(self, user_ids: list[UUID], now: datetime) -> dict[UUID, UserUsage]:
        """[usage_for_user] and the last use, for a page of accounts at once:
        the same number of queries however many accounts are on it."""

        if not user_ids:
            return {}
        async with self._session_factory() as session:
            users = (await session.scalars(select(User).where(User.id.in_(user_ids)))).all()
            owner_of = await _device_owners(session, Device.user_id.in_(user_ids))
            user_of = await self._users_by_digest(session, owner_of)
            unread = set(
                (
                    await session.scalars(
                        select(CredentialUsage.agent_host)
                        .join(VPNServer, VPNServer.agent_host == CredentialUsage.agent_host)
                        .where(VPNServer.state.in_(RUNNING_SERVER_STATES))
                        .group_by(CredentialUsage.agent_host)
                        .having(func.max(CredentialUsage.last_collected_at) < now - FRESH)
                    )
                ).all()
            )
            rows: defaultdict[UUID, list[CredentialUsage]] = defaultdict(list)
            for batch in batched(user_of, _PARAMETERS):
                for row in await session.scalars(
                    select(CredentialUsage).where(CredentialUsage.identity.in_(batch))
                ):
                    rows[user_of[row.identity]].append(row)
        return {
            user.id: UserUsage(
                traffic=AccountUsage(
                    rx_bytes=sum(row.rx_bytes for row in rows[user.id]),
                    tx_bytes=sum(row.tx_bytes for row in rows[user.id]),
                    quota_bytes=user.traffic_quota_bytes,
                    baseline_bytes=user.traffic_baseline_bytes,
                    exhausted_at=user.quota_exhausted_at,
                    renewal_day=user.traffic_renewal_day,
                    renews_at=user.traffic_renews_at,
                ),
                last_used_at=max(
                    (row.last_active_at for row in rows[user.id] if row.last_active_at),
                    default=None,
                ),
                unread=any(row.agent_host in unread for row in rows[user.id]),
            )
            for user in users
        }

    async def online_users(self, now: datetime) -> set[UUID]:
        """The accounts whose traffic moved within the last couple of reads."""

        async with self._session_factory() as session:
            moving = set(
                (
                    await session.scalars(
                        select(CredentialUsage.identity).where(
                            CredentialUsage.last_active_at >= now - FRESH
                        )
                    )
                ).all()
            )
            if not moving:
                return set()
            # ponytail: decrypts every live credential to name the few moving
            # ones; store the digest beside the credential if it gets slow.
            owner_of = await _device_owners(
                session,
                Device.state == LifecycleState.ACTIVE,
                User.state == AccountState.ACTIVE,
            )
            user_of = await self._users_by_digest(session, owner_of, live_only=True)
        return {user_of[identity] for identity in moving if identity in user_of}

    async def _users_by_digest(
        self, session: AsyncSession, owner_of: dict[UUID, UUID], *, live_only: bool = False
    ) -> dict[str, UUID]:
        return {
            digest: owner_of[device_id]
            for batch in batched(owner_of, _PARAMETERS)
            for device_id, digest in await _digests_for_devices(
                session, list(batch), self._key_material, live_only=live_only
            )
        }

    async def activity_for_devices(self, device_ids: list[UUID]) -> dict[UUID, DeviceActivity]:
        """When each device's tunnel traffic last moved, and when it was last read.

        Both, because the first alone cannot tell "quiet" from "not looked at":
        a counter nobody has read lately says nothing about now.
        """

        async with self._session_factory() as session:
            owners = await _digests_for_devices(session, device_ids, self._key_material)
            if not owners:
                return {}
            rows = (
                await session.scalars(
                    select(CredentialUsage).where(
                        CredentialUsage.identity.in_([digest for _device, digest in owners])
                    )
                )
            ).all()
        # One row per server the credential has been on.
        by_digest: defaultdict[str, list[CredentialUsage]] = defaultdict(list)
        for row in rows:
            by_digest[row.identity].append(row)
        activity: dict[UUID, DeviceActivity] = {}
        for device_id, digest in owners:
            for row in by_digest[digest]:
                seen = activity.get(device_id, DeviceActivity())
                activity[device_id] = DeviceActivity(
                    tunnel_active_at=_latest(seen.tunnel_active_at, row.last_active_at),
                    tunnel_checked_at=_latest(seen.tunnel_checked_at, row.last_collected_at),
                )
        return activity


def _latest(a: datetime | None, b: datetime | None) -> datetime | None:
    if a is None:
        return b
    if b is None:
        return a
    return max(a, b)


async def _locked_rows(
    session: AsyncSession, keys: set[CounterKey], *, create: bool = False
) -> dict[CounterKey, CredentialUsage]:
    """These counters' rows, locked for update; [create] makes missing ones.

    Always locked in the same order. The poll and a connect record the same
    server at the same moment, and each used to lock rows in the order its
    reading listed them: they deadlocked, and one of the two was lost.
    """

    columns = (CredentialUsage.agent_host, CredentialUsage.protocol, CredentialUsage.identity)
    rows: dict[CounterKey, CredentialUsage] = {}
    # Batched for the 65,535 parameters one statement may have.
    for batch in batched(sorted(keys), 1000):
        if create:
            for agent_host, own in groupby(batch, key=itemgetter(0)):
                # A row from before figures were kept per server.
                await session.execute(
                    update(CredentialUsage)
                    .where(
                        CredentialUsage.agent_host.is_(None),
                        tuple_(CredentialUsage.protocol, CredentialUsage.identity).in_(
                            [key[1:] for key in own]
                        ),
                    )
                    .values(agent_host=agent_host)
                    .execution_options(synchronize_session=False)
                )
            # Insert, then lock: two readings of a credential's first ever
            # sample would both find no row, and one insert would fail.
            await session.execute(
                postgres_insert(CredentialUsage)
                .values(
                    [
                        {"id": uuid4(), "agent_host": host, "protocol": name, "identity": identity}
                        for host, name, identity in batch
                    ]
                )
                .on_conflict_do_nothing(index_elements=["agent_host", "protocol", "identity"])
            )
        for row in await session.scalars(
            select(CredentialUsage)
            .where(tuple_(*columns).in_(batch))
            .order_by(*columns)
            .with_for_update()
        ):
            rows[(str(row.agent_host), row.protocol, row.identity)] = row
    return rows


def _fold(row: CredentialUsage, sample: UsageSample) -> bool:
    """Add a reading to its row's totals. Whether they moved."""

    if _older(sample.collected_at, row.last_collected_at):
        # Read before the reading this row already holds, and recorded
        # after it. Applying it would put an earlier figure back as the
        # last reading; if a restart came in between, the next reading
        # would then count that process's traffic a second time.
        return False

    rx_delta = _delta(reading=sample.rx_bytes, last_reading=row.last_rx_reading)
    tx_delta = _delta(reading=sample.tx_bytes, last_reading=row.last_tx_reading)

    row.rx_bytes += rx_delta
    row.tx_bytes += tx_delta
    row.last_rx_reading = sample.rx_bytes
    row.last_tx_reading = sample.tx_bytes
    row.last_collected_at = sample.collected_at
    row.updated_at = sample.sampled_at

    if rx_delta or tx_delta:
        row.last_active_at = sample.sampled_at
        return True
    return False


def _delta(*, reading: int, last_reading: int) -> int:
    """How much this reading adds to the running total.

    A reading below the last one means the serving process restarted and began
    counting again from zero, so the whole reading is new traffic.
    """

    if reading >= last_reading:
        return reading - last_reading
    return reading


def _older(collected_at: datetime, last_collected_at: datetime | None) -> bool:
    """Whether a reading was asked for before the one a row already holds.

    Equal is not older: the same read applied twice adds nothing the second
    time, because its figures are already the last reading.
    """

    return last_collected_at is not None and collected_at < last_collected_at


async def _device_owners(
    session: AsyncSession, *conditions: ColumnElement[bool]
) -> dict[UUID, UUID]:
    rows = await session.execute(
        select(Device.id, Device.user_id).join(User, User.id == Device.user_id).where(*conditions)
    )
    return {device_id: user_id for device_id, user_id in rows}


async def _digests_for_devices(
    session: AsyncSession,
    device_ids: list[UUID],
    key_material: AuthKeyMaterial,
    *,
    live_only: bool = False,
) -> list[tuple[UUID, str]]:
    """The counter digests the agent will report for these devices.

    WireGuard hashes its public key, which is already in plaintext. Xray and
    Hysteria2 hash the client UUID, which is not -- so it is decrypted here,
    for this one user, at read time. It is the price of not keeping a second
    plaintext copy of every credential.

    The apps poll the account every 30 seconds, and an account keeps every
    credential it ever had (a quota must not forget a revoked device), so
    one account can hold over a thousand. The credentials come in one query
    with their clients: one query each took about a second on such an
    account. A client whose credential is gone drops out of the join, as it
    was skipped before.
    """

    if not device_ids:
        return []

    digests: list[tuple[UUID, str]] = []

    peers_query = select(WireGuardPeer).where(WireGuardPeer.device_id.in_(device_ids))
    clients_query = (
        select(XrayClient.device_id, DeviceProtocolCredential)
        .join(DeviceProtocolCredential, DeviceProtocolCredential.id == XrayClient.credential_id)
        .where(XrayClient.device_id.in_(device_ids))
    )
    if live_only:
        peers_query = peers_query.where(WireGuardPeer.state != ProvisioningState.REVOKED)
        clients_query = clients_query.where(XrayClient.state != ProvisioningState.REVOKED)

    peers = (await session.scalars(peers_query)).all()
    digests.extend((peer.device_id, usage_digest(str(peer.public_key))) for peer in peers)

    rows = (await session.execute(clients_query)).all()
    for client_device_id, credential in rows:
        if credential.key_material_lost_at is not None:
            # Already investigated and recorded: the key that encrypted this
            # is gone, so it will fail on every read from now until the row is
            # deleted. Warning about it each time would bury a decryption
            # failure that is actually new.
            continue
        try:
            client_uuid = decrypt_xray_credential(
                EncryptedXrayCredential(
                    key_version=int(credential.key_version or 0),
                    nonce=credential.nonce or b"",
                    ciphertext=credential.ciphertext or b"",
                ),
                device_id=credential.device_id,
                credential_id=credential.id,
                key_ring=key_material.xray_encryption_keys,
            )
        except Exception:
            # A credential encrypted under a key this process no longer holds
            # is not an error worth failing an account screen over. Its bytes
            # go unattributed, which understates usage rather than inventing
            # it.
            _LOGGER.warning("could not decrypt credential %s for usage", credential.id)
            continue
        digests.append((client_device_id, usage_digest(str(client_uuid))))

    return digests
