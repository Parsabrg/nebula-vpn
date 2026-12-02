"""Where backups are copied off the server, chosen in the admin panel.

Revision ID: 20261202_0032
Revises: 20261202_0031
Create Date: 2026-12-02
"""

import sqlalchemy as sa

from alembic import op

revision = "20261202_0032"
down_revision = "20261202_0031"
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.create_table(
        "backup_settings",
        sa.Column("id", sa.UUID(), nullable=False),
        sa.Column("singleton", sa.Boolean(), server_default="true", nullable=False),
        sa.Column("offsite", sa.Boolean(), nullable=False),
        sa.Column("bucket", sa.String(length=63), server_default="", nullable=False),
        sa.Column("endpoint", sa.String(length=300), server_default="", nullable=False),
        sa.Column("key_id", sa.String(length=128), server_default="", nullable=False),
        sa.Column("secret", sa.String(length=2048), nullable=True),
        sa.Column("updated_by_admin_id", sa.UUID(), nullable=True),
        sa.Column(
            "created_at", sa.DateTime(timezone=True), server_default=sa.func.now(), nullable=False
        ),
        sa.Column(
            "updated_at", sa.DateTime(timezone=True), server_default=sa.func.now(), nullable=False
        ),
        sa.CheckConstraint("singleton", name=op.f("ck_backup_settings_singleton")),
        sa.CheckConstraint(
            "NOT offsite OR (bucket <> '' AND endpoint <> '' AND key_id <> '' "
            "AND secret IS NOT NULL)",
            name=op.f("ck_backup_settings_offsite_complete"),
        ),
        sa.CheckConstraint(
            "secret IS NULL OR secret ~ '^v1:[0-9]{1,10}:[A-Za-z0-9_-]+$'",
            name=op.f("ck_backup_settings_secret_format"),
        ),
        sa.ForeignKeyConstraint(
            ["updated_by_admin_id"],
            ["admin_users.id"],
            name=op.f("fk_backup_settings_updated_by_admin_id_admin_users"),
            ondelete="SET NULL",
        ),
        sa.PrimaryKeyConstraint("id", name=op.f("pk_backup_settings")),
        sa.UniqueConstraint("singleton", name="uq_backup_settings_singleton"),
    )


def downgrade() -> None:
    op.drop_table("backup_settings")
