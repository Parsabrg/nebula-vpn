"""DNS tunnels: several engines per server (CottenDNS, StormDNS, Soar).

Expand only: every existing row is CottenDNS; a server may now have one tunnel
per engine. Soar's key is an Ed25519 seed in base64, the others 32 hex digits.

Revision ID: 20261213_0037
Revises: 20261208_0036
Create Date: 2026-12-08
"""

import sqlalchemy as sa

from alembic import op

revision = "20261213_0037"
down_revision = "20261208_0036"
branch_labels = None
depends_on = None

_KEY_FORMAT = (
    "(engine IN ('cottendns', 'stormdns') AND key ~ '^[0-9a-f]{32}$') OR "
    "(engine = 'soar' AND key ~ '^[A-Za-z0-9+/]{43}=$')"
)


def upgrade() -> None:
    op.add_column(
        "dns_tunnels",
        sa.Column("engine", sa.String(length=16), server_default="cottendns", nullable=False),
    )
    op.alter_column("dns_tunnels", "key", type_=sa.String(length=44))
    op.drop_constraint(op.f("ck_dns_tunnels_key_format"), "dns_tunnels", type_="check")
    op.create_check_constraint(op.f("ck_dns_tunnels_key_format"), "dns_tunnels", _KEY_FORMAT)
    op.create_check_constraint(
        op.f("ck_dns_tunnels_engine_known"),
        "dns_tunnels",
        "engine IN ('cottendns', 'stormdns', 'soar')",
    )
    op.drop_constraint(op.f("uq_dns_tunnels_vpn_server_id"), "dns_tunnels", type_="unique")
    op.create_unique_constraint(
        op.f("uq_dns_tunnels_vpn_server_id_engine"), "dns_tunnels", ["vpn_server_id", "engine"]
    )


def downgrade() -> None:
    op.execute("DELETE FROM dns_tunnels WHERE engine <> 'cottendns'")
    op.drop_constraint(op.f("uq_dns_tunnels_vpn_server_id_engine"), "dns_tunnels", type_="unique")
    op.create_unique_constraint(
        op.f("uq_dns_tunnels_vpn_server_id"), "dns_tunnels", ["vpn_server_id"]
    )
    op.drop_constraint(op.f("ck_dns_tunnels_engine_known"), "dns_tunnels", type_="check")
    op.drop_constraint(op.f("ck_dns_tunnels_key_format"), "dns_tunnels", type_="check")
    op.create_check_constraint(
        op.f("ck_dns_tunnels_key_format"), "dns_tunnels", "key ~ '^[0-9a-f]{32}$'"
    )
    op.alter_column("dns_tunnels", "key", type_=sa.String(length=32))
    op.drop_column("dns_tunnels", "engine")
