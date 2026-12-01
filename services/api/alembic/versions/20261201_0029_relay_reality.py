"""Relays carry REALITY only when an administrator turns it on.

A REALITY port answers anyone and passes a stranger's connection on to the
decoy site, so through a relay every scanner costs the relay server traffic.
Existing relays lose their REALITY ports; the panel turns them back on.

Revision ID: 20261201_0029
Revises: 20261201_0028
Create Date: 2026-12-01
"""

import sqlalchemy as sa

from alembic import op

revision = "20261201_0029"
down_revision = "20261201_0028"
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.add_column(
        "relay_routes",
        sa.Column("reality", sa.Boolean(), nullable=False, server_default=sa.false()),
    )
    op.execute(
        "UPDATE relay_routes SET ports = ports - 'vless-reality-vision' - 'vless-reality-xhttp'"
    )


def downgrade() -> None:
    op.drop_column("relay_routes", "reality")
