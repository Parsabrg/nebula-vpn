"""WireGuard preshared keys: generation and envelope encryption at rest.

A preshared key is WireGuard's optional symmetric secret, mixed into the
handshake beside Curve25519. With one, a recorded session stays sealed even
if Curve25519 is later broken by a quantum computer ("harvest now, decrypt
later"); see docs/threat-model.md.

Encrypted with the same key ring as Xray client UUIDs, in the credential's
own ciphertext/nonce/key_version columns, but under its own AAD prefix: a
ciphertext of one kind can never be opened as the other.
"""

import base64
import secrets
from dataclasses import dataclass, field
from uuid import UUID

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

from nebula_api.models.provisioning import DeviceProtocolCredential
from nebula_api.provisioning.xray_credentials import (
    XRAY_ENCRYPTION_KEY_BYTES,
    XRAY_NONCE_BYTES,
    XrayEncryptionKeyRing,
    key_fingerprint,
)

PRESHARED_KEY_BYTES = 32
_AAD_PREFIX = b"nebula:wireguard-preshared-key:v1\x00"


class PresharedKeyUnreadable(ValueError):
    """The stored key could not be decrypted; never says why."""


@dataclass(frozen=True, slots=True)
class PresharedKey:
    """The base64 form WireGuard configs use. Secret: never in a repr."""

    value: str = field(repr=False)


def generate_preshared_key() -> PresharedKey:
    return PresharedKey(base64.b64encode(secrets.token_bytes(PRESHARED_KEY_BYTES)).decode())


def _aad(credential: DeviceProtocolCredential, key_version: int) -> bytes:
    return (
        _AAD_PREFIX
        + key_version.to_bytes(4, "big")
        + UUID(str(credential.device_id)).bytes
        + UUID(str(credential.id)).bytes
    )


def store_preshared_key(
    credential: DeviceProtocolCredential,
    psk: PresharedKey,
    *,
    key_version: int,
    key_ring: XrayEncryptionKeyRing,
) -> None:
    """Encrypt `psk` onto the credential (its id must already be assigned)."""

    key = key_ring[key_version]
    if len(key) != XRAY_ENCRYPTION_KEY_BYTES:
        raise ValueError("encryption key ring is invalid")
    nonce = secrets.token_bytes(XRAY_NONCE_BYTES)
    credential.ciphertext = AESGCM(key).encrypt(
        nonce, base64.b64decode(psk.value), _aad(credential, key_version)
    )
    credential.nonce = nonce
    credential.key_version = str(key_version)
    credential.key_fingerprint = key_fingerprint(key)


def clear_preshared_key(credential: DeviceProtocolCredential) -> None:
    credential.ciphertext = None
    credential.nonce = None
    credential.key_version = None
    credential.key_fingerprint = None


def read_preshared_key(
    credential: DeviceProtocolCredential, key_ring: XrayEncryptionKeyRing
) -> PresharedKey | None:
    """The credential's key, None if it has none; raises PresharedKeyUnreadable
    if it has one that does not decrypt."""

    if credential.ciphertext is None:
        return None
    try:
        version = int(credential.key_version or "")
        plaintext = AESGCM(key_ring[version]).decrypt(
            credential.nonce or b"", credential.ciphertext, _aad(credential, version)
        )
    except (InvalidTag, KeyError, TypeError, ValueError):
        raise PresharedKeyUnreadable from None
    if len(plaintext) != PRESHARED_KEY_BYTES:
        raise PresharedKeyUnreadable
    return PresharedKey(base64.b64encode(plaintext).decode())
