"""Email delivery chosen in the admin panel, and its test email.

Revision ID: 20261202_0030
Revises: 20261201_0029
Create Date: 2026-12-02
"""

import sqlalchemy as sa

from alembic import op

revision = "20261202_0030"
down_revision = "20261201_0029"
branch_labels = None
depends_on = None

_TEMPLATES = "'account_request_review', 'user_activation', 'password_reset', 'request_rejected'"


def _templates(codes: str) -> None:
    op.drop_constraint(
        op.f("ck_email_deliveries_template_code_vocabulary"), "email_deliveries", type_="check"
    )
    op.create_check_constraint(
        op.f("ck_email_deliveries_template_code_vocabulary"),
        "email_deliveries",
        f"template_code IN ({codes})",
    )


def upgrade() -> None:
    op.create_table(
        "mail_settings",
        sa.Column("id", sa.UUID(), nullable=False),
        sa.Column("singleton", sa.Boolean(), server_default="true", nullable=False),
        sa.Column("provider", sa.String(length=8), nullable=False),
        sa.Column("email_from", sa.String(length=320), nullable=False),
        sa.Column("smtp_host", sa.String(length=255), server_default="", nullable=False),
        sa.Column("smtp_port", sa.Integer(), server_default="587", nullable=False),
        sa.Column("smtp_username", sa.String(length=320), server_default="", nullable=False),
        sa.Column("smtp_security", sa.String(length=8), server_default="starttls", nullable=False),
        sa.Column("secret", sa.String(length=2048), nullable=True),
        sa.Column("updated_by_admin_id", sa.UUID(), nullable=True),
        sa.Column(
            "created_at", sa.DateTime(timezone=True), server_default=sa.func.now(), nullable=False
        ),
        sa.Column(
            "updated_at", sa.DateTime(timezone=True), server_default=sa.func.now(), nullable=False
        ),
        sa.CheckConstraint("singleton", name=op.f("ck_mail_settings_singleton")),
        sa.CheckConstraint(
            "provider IN ('smtp', 'resend')", name=op.f("ck_mail_settings_provider_vocabulary")
        ),
        sa.CheckConstraint(
            "smtp_security IN ('starttls', 'tls', 'none')",
            name=op.f("ck_mail_settings_smtp_security_vocabulary"),
        ),
        sa.CheckConstraint(
            "char_length(email_from) BETWEEN 3 AND 320",
            name=op.f("ck_mail_settings_email_from_length"),
        ),
        sa.CheckConstraint(
            "smtp_port BETWEEN 1 AND 65535", name=op.f("ck_mail_settings_smtp_port_range")
        ),
        sa.CheckConstraint(
            "secret IS NULL OR secret ~ '^v1:[0-9]{1,10}:[A-Za-z0-9_-]+$'",
            name=op.f("ck_mail_settings_secret_format"),
        ),
        sa.ForeignKeyConstraint(
            ["updated_by_admin_id"],
            ["admin_users.id"],
            name=op.f("fk_mail_settings_updated_by_admin_id_admin_users"),
            ondelete="SET NULL",
        ),
        sa.PrimaryKeyConstraint("id", name=op.f("pk_mail_settings")),
        sa.UniqueConstraint("singleton", name="uq_mail_settings_singleton"),
    )
    _templates(f"{_TEMPLATES}, 'mail_test'")


def downgrade() -> None:
    op.execute("DELETE FROM email_deliveries WHERE template_code = 'mail_test'")
    _templates(_TEMPLATES)
    op.drop_table("mail_settings")
