"""A name at Cloudflare for each joined server, its backup route.

Revision ID: 20261228_0041
Revises: 20261228_0040
Create Date: 2026-12-28
"""

import sqlalchemy as sa

from alembic import op

revision = "20261228_0041"
down_revision = "20261228_0040"
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.add_column("vpn_servers", sa.Column("cdn_host", sa.String(253), nullable=True))
    op.add_column(
        "vpn_servers",
        sa.Column("cdn_ready", sa.Boolean(), nullable=False, server_default=sa.text("false")),
    )
    op.create_check_constraint(
        op.f("ck_vpn_servers_cdn_host_format"),
        "vpn_servers",
        "cdn_host IS NULL OR (cdn_host ~ '^[a-z0-9.-]+$' AND length(cdn_host) <= 253)",
    )
    op.create_unique_constraint("uq_vpn_servers_cdn_host", "vpn_servers", ["cdn_host"])


def downgrade() -> None:
    op.drop_constraint("uq_vpn_servers_cdn_host", "vpn_servers", type_="unique")
    op.drop_constraint(op.f("ck_vpn_servers_cdn_host_format"), "vpn_servers", type_="check")
    op.drop_column("vpn_servers", "cdn_ready")
    op.drop_column("vpn_servers", "cdn_host")
