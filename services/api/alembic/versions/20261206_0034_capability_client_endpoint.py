"""The endpoint an agent last gave clients of each server profile.

Revision ID: 20261206_0034
Revises: 20261202_0033
Create Date: 2026-12-06
"""

import sqlalchemy as sa
from sqlalchemy.dialects import postgresql

from alembic import op

revision = "20261206_0034"
down_revision = "20261202_0033"
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.add_column(
        "server_protocol_capabilities",
        sa.Column("client_endpoint", postgresql.JSONB(astext_type=sa.Text()), nullable=True),
    )
    op.add_column(
        "server_protocol_capabilities",
        sa.Column("client_endpoint_at", sa.DateTime(timezone=True), nullable=True),
    )


def downgrade() -> None:
    op.drop_column("server_protocol_capabilities", "client_endpoint_at")
    op.drop_column("server_protocol_capabilities", "client_endpoint")
