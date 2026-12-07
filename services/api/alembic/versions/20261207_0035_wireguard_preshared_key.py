"""Let a WireGuard credential hold an encrypted preshared key.

A preshared key is mixed into WireGuard's handshake beside Curve25519, so a
recorded session stays sealed even if Curve25519 is broken later ("harvest
now, decrypt later"). It is a per-peer secret, kept like an Xray client's:
AES-GCM in the credential's existing ciphertext/nonce/key_version columns.
The check that forbade any encrypted material on a WireGuard credential goes;
`aead_tuple_complete` still requires the three columns together.

No backfill: a key is created when an app that supports one asks for the
peer (see provisioning/service.py).

Revision ID: 20261207_0035
Revises: 20261206_0034
Create Date: 2026-12-07
"""

from alembic import op

revision = "20261207_0035"
down_revision = "20261206_0034"
branch_labels = None
depends_on = None

_TABLE = "device_protocol_credentials"
_CHECK = "ck_device_protocol_credentials_wireguard_no_encrypted_secret"


def upgrade() -> None:
    op.drop_constraint(op.f(_CHECK), _TABLE, type_="check")


def downgrade() -> None:
    # The keys are dropped, not kept: the older schema has nowhere for them.
    # Peers that had one keep it on the servers until their next apply.
    op.execute(
        "UPDATE device_protocol_credentials SET ciphertext = NULL, nonce = NULL, "
        "key_version = NULL, "
        "key_fingerprint = NULL WHERE kind = 'wireguard_public'"
    )
    op.create_check_constraint(
        op.f(_CHECK),
        _TABLE,
        "kind <> 'wireguard_public' OR "
        "(ciphertext IS NULL AND nonce IS NULL AND key_version IS NULL)",
    )
