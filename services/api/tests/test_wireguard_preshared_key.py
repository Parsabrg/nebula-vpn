"""WireGuard preshared keys: created for apps that support them, kept across
reconnects, removed for apps that do not, encrypted at rest, sent to the
agent only when set."""

import asyncio
import base64
from typing import Any
from unittest.mock import MagicMock
from uuid import uuid4

import httpx
import pytest
from test_provisioning_service import (
    CLIENT_PUBLIC_KEY,
    DEVICE_ID,
    NETWORK_PREFIX,
    USER_ID,
    FakeAgentClient,
    _added,
    _agent_builder,
    _credential_for,
    _happy_fixtures,
    _key_material,
    _live_peer,
    _provision_response,
    make_service,
    make_session,
)

from nebula_api.agent_client.client import AgentClient
from nebula_api.agent_client.models import ProvisionDeviceRequest, ReconcileRequest
from nebula_api.devices.schemas import RequestPeerRequest, WireGuardPeerResponse
from nebula_api.models.provisioning import DeviceProtocolCredential, WireGuardPeer
from nebula_api.provisioning.service import ProvisioningService, RequestPeerResult
from nebula_api.provisioning.wireguard_psk import (
    PresharedKeyUnreadable,
    clear_preshared_key,
    generate_preshared_key,
    read_preshared_key,
    store_preshared_key,
)
from nebula_api.settings import Settings

KEY_RING = {1: b"x" * 32}


def _credential() -> DeviceProtocolCredential:
    credential = DeviceProtocolCredential(kind="wireguard_public")
    credential.id = uuid4()
    credential.device_id = uuid4()
    return credential


async def _request(service: ProvisioningService, *, supported: bool) -> RequestPeerResult:
    return await service.request_peer(
        user_id=USER_ID,
        device_id=DEVICE_ID,
        server_code="vps-1",
        protocol_profile_code="wireguard-native",
        public_key=CLIENT_PUBLIC_KEY,
        network_prefix=NETWORK_PREFIX,
        request_id=uuid4(),
        preshared_key_supported=supported,
    )


# --- the envelope ------------------------------------------------------------


def test_a_key_round_trips_through_its_envelope() -> None:
    credential = _credential()
    psk = generate_preshared_key()
    store_preshared_key(credential, psk, key_version=1, key_ring=KEY_RING)

    assert len(base64.b64decode(psk.value)) == 32
    assert credential.key_version == "1"
    assert credential.key_fingerprint is not None
    assert read_preshared_key(credential, KEY_RING) == psk
    assert psk.value not in repr(psk)


def test_no_key_reads_as_none_and_clearing_removes_one() -> None:
    credential = _credential()
    assert read_preshared_key(credential, KEY_RING) is None
    store_preshared_key(credential, generate_preshared_key(), key_version=1, key_ring=KEY_RING)
    clear_preshared_key(credential)
    assert credential.ciphertext is None
    assert credential.nonce is None
    assert credential.key_version is None


def test_a_key_bound_to_another_credential_does_not_open() -> None:
    credential = _credential()
    store_preshared_key(credential, generate_preshared_key(), key_version=1, key_ring=KEY_RING)
    credential.id = uuid4()
    with pytest.raises(PresharedKeyUnreadable):
        read_preshared_key(credential, KEY_RING)


@pytest.mark.parametrize("ring", [{1: b"y" * 32}, {2: b"x" * 32}])
def test_a_wrong_or_missing_key_does_not_open(ring: dict[int, bytes]) -> None:
    credential = _credential()
    store_preshared_key(credential, generate_preshared_key(), key_version=1, key_ring=KEY_RING)
    with pytest.raises(PresharedKeyUnreadable):
        read_preshared_key(credential, ring)


def test_a_malformed_key_ring_is_refused() -> None:
    with pytest.raises(ValueError, match="key ring"):
        store_preshared_key(
            _credential(), generate_preshared_key(), key_version=1, key_ring={1: b"short"}
        )


def test_a_plaintext_of_the_wrong_length_is_unreadable() -> None:
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM

    from nebula_api.provisioning import wireguard_psk

    credential = _credential()
    credential.nonce = b"n" * 12
    credential.key_version = "1"
    credential.ciphertext = AESGCM(KEY_RING[1]).encrypt(
        credential.nonce, b"short", wireguard_psk._aad(credential, 1)
    )
    with pytest.raises(PresharedKeyUnreadable):
        read_preshared_key(credential, KEY_RING)


# --- request_peer ------------------------------------------------------------


def test_a_new_peer_gets_a_key_when_the_app_supports_one() -> None:
    session = make_session(_happy_fixtures())
    agent = FakeAgentClient(provision=_provision_response())
    service = make_service(session, agent_builder=_agent_builder(agent))

    result = asyncio.run(_request(service, supported=True))

    credential = _added(session, DeviceProtocolCredential)
    assert result.preshared_key is not None
    assert agent.provision_calls[0].preshared_key == result.preshared_key
    assert read_preshared_key(credential, _key_material().xray_encryption_keys) is not None
    assert result.preshared_key not in repr(result)


def test_an_older_app_gets_a_peer_without_a_key() -> None:
    session = make_session(_happy_fixtures())
    agent = FakeAgentClient(provision=_provision_response())
    service = make_service(session, agent_builder=_agent_builder(agent))

    result = asyncio.run(_request(service, supported=False))

    assert result.preshared_key is None
    assert agent.provision_calls[0].preshared_key is None
    assert _added(session, DeviceProtocolCredential).ciphertext is None


def _reconnect(credential_setup: Any, *, supported: bool) -> tuple[RequestPeerResult, MagicMock]:
    peer = _live_peer()
    credential = _credential_for(peer)
    credential.device_id = DEVICE_ID
    credential.ciphertext = None
    credential.nonce = None
    credential.key_version = None
    credential_setup(credential)
    session = make_session(
        _happy_fixtures({WireGuardPeer: peer, DeviceProtocolCredential: credential})
    )
    agent = FakeAgentClient(provision=_provision_response(applied_generation=2))
    service = make_service(session, agent_builder=_agent_builder(agent))
    return asyncio.run(_request(service, supported=supported)), credential


def test_a_reconnect_keeps_the_key_the_peer_already_has() -> None:
    existing = generate_preshared_key()

    def setup(credential: MagicMock) -> None:
        store_preshared_key(
            credential, existing, key_version=1, key_ring=_key_material().xray_encryption_keys
        )

    result, _ = _reconnect(setup, supported=True)
    assert result.preshared_key == existing.value


def test_an_existing_peer_without_a_key_gets_one_on_its_next_connect() -> None:
    result, credential = _reconnect(lambda credential: None, supported=True)
    assert result.preshared_key is not None
    assert credential.ciphertext is not None


def test_a_key_that_no_longer_decrypts_is_replaced() -> None:
    def setup(credential: MagicMock) -> None:
        store_preshared_key(
            credential, generate_preshared_key(), key_version=1, key_ring={1: b"z" * 32}
        )

    result, credential = _reconnect(setup, supported=True)
    assert result.preshared_key is not None
    assert read_preshared_key(credential, _key_material().xray_encryption_keys) is not None


def test_an_older_app_reconnecting_has_its_key_removed() -> None:
    # Otherwise the handshake fails: the server would expect a key that app
    # cannot put in its config.
    def setup(credential: MagicMock) -> None:
        store_preshared_key(
            credential,
            generate_preshared_key(),
            key_version=1,
            key_ring=_key_material().xray_encryption_keys,
        )

    result, credential = _reconnect(setup, supported=False)
    assert result.preshared_key is None
    assert credential.ciphertext is None


# --- HTTP and agent contracts --------------------------------------------------


def test_the_request_flag_defaults_off_for_older_apps() -> None:
    request = RequestPeerRequest(
        server_code="vps-1", protocol_profile_code="wireguard-native", public_key=CLIENT_PUBLIC_KEY
    )
    assert request.supports_preshared_key is False


def test_the_response_never_shows_the_key_in_its_repr() -> None:
    psk = generate_preshared_key().value
    response = WireGuardPeerResponse(
        peer_id=uuid4(),
        assigned_address="10.77.0.2",
        server_public_key="B" * 43 + "=",
        listen_port=51820,
        public_endpoint="vps1.example.com:51820",
        client_dns="10.77.0.1",
        client_allowed_ips="0.0.0.0/0",
        persistent_keepalive_seconds=25,
        preshared_key=psk,
    )
    assert psk not in repr(response)
    assert response.model_dump()["preshared_key"] == psk


def test_a_malformed_key_is_refused_by_the_agent_model() -> None:
    with pytest.raises(ValueError, match="preshared key"):
        ReconcileRequest(
            correlation_id=uuid4(),
            target_kind="wireguard_peer",
            target_id=uuid4(),
            public_key=CLIENT_PUBLIC_KEY,
            assigned_address="10.77.0.2",
            desired_generation=1,
            preshared_key="nope",
        )


def _provision_request(preshared_key: str | None) -> ProvisionDeviceRequest:
    return ProvisionDeviceRequest(
        idempotency_key=uuid4(),
        correlation_id=uuid4(),
        target_kind="wireguard_peer",
        target_id=uuid4(),
        desired_generation=1,
        public_key=CLIENT_PUBLIC_KEY,
        assigned_address="10.77.0.2",
        preshared_key=preshared_key,
    )


@pytest.mark.parametrize("with_key", [False, True])
def test_the_key_is_sent_to_the_agent_only_when_set(with_key: bool) -> None:
    # An agent from before preshared keys rejects the field outright.
    psk = generate_preshared_key().value if with_key else None
    sent: list[dict[str, Any]] = []

    def handler(request: httpx.Request) -> httpx.Response:
        import json

        sent.append(json.loads(request.content))
        return httpx.Response(200, json=_provision_response().model_dump(mode="json"))

    async def run() -> None:
        async with AgentClient(
            agent_host="agent.test",
            agent_port=9443,
            settings=Settings(),
            transport=httpx.MockTransport(handler),
        ) as agent:
            await agent.provision_device(_provision_request(psk))

    asyncio.run(run())
    assert ("preshared_key" in sent[0]) is with_key
    if with_key:
        assert sent[0]["preshared_key"] == psk
