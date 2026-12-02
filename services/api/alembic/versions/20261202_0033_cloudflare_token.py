"""The Cloudflare API token, saved in the admin panel.

Revision ID: 20261202_0033
Revises: 20261202_0032
Create Date: 2026-12-02
"""

import sqlalchemy as sa

from alembic import op

revision = "20261202_0033"
down_revision = "20261202_0032"
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.create_table(
        "cloudflare_token",
        sa.Column("id", sa.UUID(), nullable=False),
        sa.Column("singleton", sa.Boolean(), server_default="true", nullable=False),
        sa.Column("secret", sa.String(length=2048), nullable=False),
        sa.Column("updated_by_admin_id", sa.UUID(), nullable=True),
        sa.Column(
            "created_at", sa.DateTime(timezone=True), server_default=sa.func.now(), nullable=False
        ),
        sa.Column(
            "updated_at", sa.DateTime(timezone=True), server_default=sa.func.now(), nullable=False
        ),
        sa.CheckConstraint("singleton", name=op.f("ck_cloudflare_token_singleton")),
        sa.CheckConstraint(
            "secret ~ '^v1:[0-9]{1,10}:[A-Za-z0-9_-]+$'",
            name=op.f("ck_cloudflare_token_secret_format"),
        ),
        sa.ForeignKeyConstraint(
            ["updated_by_admin_id"],
            ["admin_users.id"],
            name=op.f("fk_cloudflare_token_updated_by_admin_id_admin_users"),
            ondelete="SET NULL",
        ),
        sa.PrimaryKeyConstraint("id", name=op.f("pk_cloudflare_token")),
        sa.UniqueConstraint("singleton", name="uq_cloudflare_token_singleton"),
    )


def downgrade() -> None:
    op.drop_table("cloudflare_token")
