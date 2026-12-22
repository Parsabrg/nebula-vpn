"""Real WireGuardDriver: fixed `wg`/`wg-quick` subprocess calls, never a shell.

`ip` is deliberately not used here -- interface creation (`ip link add wg0
type wireguard`) is one-time host provisioning (systemd ExecStartPre /
`wg-quick up`), not something this driver does per-request. This keeps the
driver's own subprocess surface to exactly wg/wg-quick, both fixed absolute
paths read from Settings, never derived from request data.
"""

import asyncio
from collections.abc import Callable
from dataclasses import dataclass, field
from datetime import UTC, datetime
from pathlib import Path

import anyio

from nebula_agent import __version__
from nebula_agent.drivers._exec import run_fixed_argv
from nebula_agent.drivers.base import (
    DisableDeviceRequest,
    DisableDeviceResponse,
    EnableDeviceRequest,
    EnableDeviceResponse,
    HealthRequest,
    HealthResponse,
    ProvisionDeviceRequest,
    ProvisionDeviceResponse,
    ReconcileRequest,
    ReconcileResponse,
    RevokeDeviceRequest,
    RevokeDeviceResponse,
)
from nebula_agent.drivers.config_store import (
    ConfigStore,
    DesiredInterfaceState,
    IPAddress,
    RenderedPeer,
    WireGuardInterfaceIdentity,
)
from nebula_agent.drivers.errors import ApplyError, RollbackFailedError, ValidationError
from nebula_agent.settings import Settings

_PUBKEY_TIMEOUT_SECONDS = 5.0
_SYNCCONF_TIMEOUT_SECONDS = 15.0
_SHOW_TIMEOUT_SECONDS = 5.0


def build_pubkey_argv(settings: Settings) -> list[str]:
    return [str(settings.wg_binary), "pubkey"]


def build_syncconf_argv(settings: Settings, candidate: Path) -> list[str]:
    return [str(settings.wg_binary), "syncconf", settings.wg_interface, str(candidate)]


def build_show_dump_argv(settings: Settings) -> list[str]:
    return [str(settings.wg_binary), "show", settings.wg_interface, "dump"]


def validate_address_in_client_pool(settings: Settings, peer: RenderedPeer) -> None:
    """Protocol-specific validation the driver owns (docs/architecture.md):
    the assigned address must fall inside the server's configured client
    pool, beyond what the DB's masklen-only CHECK constraint enforces."""

    if peer.assigned_address not in settings.wg_client_pool:
        raise ValidationError("assigned_address is outside wg_client_pool")


@dataclass(frozen=True, slots=True)
class LivePeer:
    allowed_ips: str
    # None when the peer has none (`wg` prints "(none)"). Secret: no repr.
    preshared_key: str | None = field(default=None, repr=False)


def parse_show_dump(output: str) -> dict[str, LivePeer]:
    """Maps public_key -> its live peer from `wg show <interface> dump` output.
    The first line (interface identity: private-key/public-key/listen-port/
    fwmark) is skipped; only rows shaped like a peer line (4+ tab-separated
    fields) are kept. The output holds keys: never log it."""

    peers: dict[str, LivePeer] = {}
    lines = output.strip("\n").split("\n")
    for line in lines[1:]:
        if not line:
            continue
        fields = line.split("\t")
        if len(fields) < 4:
            continue
        public_key, preshared_key, _endpoint, allowed_ips = fields[:4]
        peers[public_key] = LivePeer(
            allowed_ips=allowed_ips,
            preshared_key=None if preshared_key == "(none)" else preshared_key,
        )
    return peers


def expected_allowed_ips(address: IPAddress) -> str:
    return f"{address}/32" if address.version == 4 else f"{address}/128"


class NativeWireGuardDriver:
    """Satisfies the WireGuardDriver Protocol (see drivers/base.py) against a
    real WireGuard interface that already exists on the host."""

    def __init__(self, settings: Settings, config_store: ConfigStore) -> None:
        self._settings = settings
        self._config_store = config_store
        self._server_public_key: str | None = None
        self._apply_lock = asyncio.Lock()

    async def _server_pubkey(self) -> str:
        if self._server_public_key is None:
            private_key_path = anyio.Path(str(self._settings.wg_server_private_key_file))
            private_key_bytes = await private_key_path.read_bytes()
            result = await run_fixed_argv(
                build_pubkey_argv(self._settings),
                timeout_seconds=_PUBKEY_TIMEOUT_SECONDS,
                stdin=private_key_bytes,
            )
            if result.returncode != 0:
                raise ApplyError("failed to derive the server public key")
            self._server_public_key = result.stdout.decode().strip()
        return self._server_public_key

    def _last_applied_generation(self, current: DesiredInterfaceState, public_key: str) -> int:
        """What a failed apply reports: the peer's own last-known-good
        generation (0 if it was never successfully applied) -- never a
        global counter, since peers are independently provisioned."""

        previous = current.peer(public_key)
        return 0 if previous is None else previous.generation

    def _interface_identity(self) -> WireGuardInterfaceIdentity:
        """The server's own key and port, read from the configured file.

        Included in every rendered config because `wg syncconf` resets what
        the file omits: a peer-only file wiped the interface's own key and
        port on each apply, leaving an interface that could not handshake and
        had moved to a port nothing was firewalled for.
        """

        private_key = Path(self._settings.wg_server_private_key_file).read_text().strip()
        return WireGuardInterfaceIdentity(
            private_key=private_key, listen_port=self._settings.wg_listen_port
        )

    async def _rollback(self) -> None:
        candidate = self._config_store.write_candidate_atomically(
            self._config_store.rollback_text(self._interface_identity())
        )
        try:
            await self._syncconf(candidate)
        except ApplyError as error:
            raise RollbackFailedError(str(error)) from error

    async def _syncconf(self, candidate: Path) -> None:
        result = await run_fixed_argv(
            build_syncconf_argv(self._settings, candidate),
            timeout_seconds=_SYNCCONF_TIMEOUT_SECONDS,
        )
        if result.returncode != 0:
            raise ApplyError(result.stderr.decode(errors="replace").strip())

    async def _apply_delta(self, desired: DesiredInterfaceState) -> None:
        """Render and apply -- on any apply failure, roll back to the
        last-known-good state before surfacing the error, so the interface
        never sits at a half-applied config.

        This used to validate the candidate with `wg-quick strip` first, but
        `wg-quick` unconditionally requires real root (`[[ $UID == 0 ]]`,
        checked before it even looks at its subcommand) -- fundamentally
        incompatible with this service's `CAP_NET_ADMIN`-only privilege
        model, confirmed against a real deployment where every apply failed
        at that step. It was also redundant: render_candidate's output is
        always exactly the [Peer]-only format `wg syncconf` expects (nothing
        else ever writes this file), and `wg syncconf` performs its own
        parsing/validation, surfacing failures through the same ApplyError
        path below."""

        text = self._config_store.render_candidate(desired, self._interface_identity())
        candidate = self._config_store.write_candidate_atomically(text)

        try:
            await self._syncconf(candidate)
        except ApplyError:
            await self._rollback()
            raise

        self._config_store.promote_candidate_to_last_known_good(candidate)

    async def _change(
        self,
        public_key: str,
        edit: Callable[[DesiredInterfaceState], DesiredInterfaceState],
    ) -> int | None:
        """Apply one change to the recorded peers. None when it applied, else
        the generation this peer is still at.

        One at a time: each change reads the recorded peers, edits them and
        writes them back through one candidate file. Two at once would lose
        one's peer, or bring back a peer the other had just revoked."""

        async with self._apply_lock:
            current = self._config_store.read_last_known_good()
            try:
                await self._apply_delta(edit(current))
            except (ValidationError, ApplyError):
                return self._last_applied_generation(current, public_key)
        return None

    async def provision_device(self, request: ProvisionDeviceRequest) -> ProvisionDeviceResponse:
        peer = RenderedPeer(
            public_key=request.public_key,
            assigned_address=request.assigned_address,
            persistent_keepalive_seconds=request.persistent_keepalive_seconds,
            generation=request.desired_generation,
            preshared_key=request.preshared_key,
        )
        validate_address_in_client_pool(self._settings, peer)

        common = {
            "server_public_key": await self._server_pubkey(),
            "listen_port": self._settings.wg_listen_port,
            "public_endpoint": self._settings.wg_public_endpoint,
            "client_dns": str(self._settings.wg_client_dns),
            "client_allowed_ips": self._settings.wg_client_allowed_ips,
            "persistent_keepalive_seconds": self._settings.wg_persistent_keepalive_seconds,
        }
        still_at = await self._change(request.public_key, lambda state: state.with_peer(peer))
        if still_at is not None:
            return ProvisionDeviceResponse(
                state="failed",
                applied_generation=still_at,
                error_code="apply_failed",
                **common,
            )
        return ProvisionDeviceResponse(
            state="active",
            applied_generation=request.desired_generation,
            **common,
        )

    async def revoke_device(self, request: RevokeDeviceRequest) -> RevokeDeviceResponse:
        key = request.public_key
        still_at = await self._change(key, lambda state: state.without_peer(key))
        if still_at is not None:
            return RevokeDeviceResponse(
                state="failed",
                applied_generation=still_at,
                revoked_at=datetime.now(UTC),
                error_code="apply_failed",
            )
        return RevokeDeviceResponse(
            state="revoked",
            applied_generation=request.desired_generation,
            revoked_at=datetime.now(UTC),
        )

    async def enable_device(self, request: EnableDeviceRequest) -> EnableDeviceResponse:
        peer = RenderedPeer(
            public_key=request.public_key,
            assigned_address=request.assigned_address,
            generation=request.desired_generation,
            preshared_key=request.preshared_key,
        )
        validate_address_in_client_pool(self._settings, peer)
        still_at = await self._change(request.public_key, lambda state: state.with_peer(peer))
        if still_at is not None:
            return EnableDeviceResponse(
                state="failed",
                applied_generation=still_at,
                error_code="apply_failed",
            )
        return EnableDeviceResponse(state="enabled", applied_generation=request.desired_generation)

    async def disable_device(self, request: DisableDeviceRequest) -> DisableDeviceResponse:
        key = request.public_key
        still_at = await self._change(key, lambda state: state.without_peer(key))
        if still_at is not None:
            return DisableDeviceResponse(
                state="failed",
                applied_generation=still_at,
                error_code="apply_failed",
            )
        return DisableDeviceResponse(
            state="disabled", applied_generation=request.desired_generation
        )

    async def health(self, request: HealthRequest) -> HealthResponse:
        result = await run_fixed_argv(
            build_show_dump_argv(self._settings), timeout_seconds=_SHOW_TIMEOUT_SECONDS
        )
        if result.returncode != 0:
            return HealthResponse(
                state="unreachable",
                observed_at=datetime.now(UTC),
                agent_version=__version__,
                interface_up=False,
                peer_count=0,
                error_code="show_failed",
            )
        peers = parse_show_dump(result.stdout.decode(errors="replace"))
        return HealthResponse(
            state="healthy",
            observed_at=datetime.now(UTC),
            agent_version=__version__,
            interface_up=True,
            peer_count=len(peers),
        )

    async def reconcile(self, request: ReconcileRequest) -> ReconcileResponse:
        """Compares two independent views: the live kernel peer table (via
        `wg show dump`, which knows nothing about generations) and this
        driver's own last-known-good record (which does) -- both must agree
        with the request for an in_sync outcome."""

        result = await run_fixed_argv(
            build_show_dump_argv(self._settings), timeout_seconds=_SHOW_TIMEOUT_SECONDS
        )
        if result.returncode != 0:
            return ReconcileResponse(
                outcome="ambiguous", observed_generation=None, error_code="show_failed"
            )

        live_peers = parse_show_dump(result.stdout.decode(errors="replace"))
        live = live_peers.get(request.public_key)
        recorded = self._config_store.read_last_known_good().peer(request.public_key)

        if live is None or recorded is None:
            return ReconcileResponse(outcome="drift_detected", observed_generation=None)

        address_matches = (
            live.allowed_ips == expected_allowed_ips(request.assigned_address)
            and recorded.assigned_address == request.assigned_address
        )
        if not address_matches:
            return ReconcileResponse(outcome="ambiguous", observed_generation=recorded.generation)

        # Only checked when the API sends one: a peer it wants present with a
        # key. A missing or different key is drift the API repairs by
        # provisioning the peer again, which writes the key it holds.
        if request.preshared_key is not None and (
            live.preshared_key != request.preshared_key
            or recorded.preshared_key != request.preshared_key
        ):
            return ReconcileResponse(outcome="drift_detected", observed_generation=None)

        return ReconcileResponse(outcome="in_sync", observed_generation=recorded.generation)
