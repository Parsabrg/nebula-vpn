"""Email delivery from the admin panel: SMTP or Resend, the sender, and a test.

Saved here, it overrides the installer's NEBULA_EMAIL_* for the mail worker,
which reads it before each batch. The SMTP password or Resend key is never
stored in the clear: AES-256-GCM under NEBULA_SETTINGS_ENCRYPTION_KEY_FILE,
a random 96-bit nonce per save and the purpose as associated data, in the
form "v1:<key version>:<base64url nonce + ciphertext>". The worker decrypts
it with the same file (nebula_worker/saved_mail.py); the panel only ever
learns whether one is saved.
"""

import base64
import json
import re
import secrets
from datetime import UTC, datetime
from pathlib import Path
from typing import Literal, cast
from uuid import UUID, uuid4

from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from fastapi import APIRouter, HTTPException, Request, Response, status
from pydantic import BaseModel, ConfigDict, Field
from sqlalchemy import delete, select
from sqlalchemy.ext.asyncio import AsyncSession

from nebula_api.accounts.email_outbox import (
    EmailOutboxRedisClient,
    EmailOutboxUnavailable,
    stage_email_payload,
)
from nebula_api.auth.admin_authorization import authorize_admin_mutation, require_admin_session
from nebula_api.auth.audit import add_audit_event
from nebula_api.auth.http import apply_auth_response_headers
from nebula_api.db.engine import SessionFactory, create_session_factory
from nebula_api.models.identity import AdminUser
from nebula_api.models.operations import EmailDelivery, MailSettings
from nebula_api.models.types import AdminRole
from nebula_api.settings import Settings

# Shared with the worker, which re-implements the decryption; keep in sync.
SECRET_PURPOSE = b"nebula:mail-secret:v1"
_SECRET = re.compile(r"^v1:([0-9]{1,10}):([A-Za-z0-9_-]+)$")
_LABEL = r"[A-Za-z0-9]([A-Za-z0-9-]{0,62}[A-Za-z0-9])?"
_HOST = re.compile(rf"^(?=.{{1,253}}$){_LABEL}(\.{_LABEL})*$")
_TEST_PAYLOAD_TTL_SECONDS = 3_600

router = APIRouter(prefix="/v1/admin/mail", tags=["admin-mail"])
# Owners only: whoever sets this receives every password-reset link.
_ROLES = frozenset({AdminRole.OWNER})


class SettingsKeyMissing(RuntimeError):
    """No settings key file: a password or API key cannot be saved."""


def load_key(settings: Settings) -> bytes | None:
    path: Path | None = settings.settings_encryption_key_file
    if path is None:
        return None
    key = path.read_bytes()
    if len(key) != 32:
        raise ValueError("the settings encryption key must be 32 bytes")
    return key


def encrypt_secret(key: bytes, version: int, plain: str, purpose: bytes = SECRET_PURPOSE) -> str:
    """The purpose is bound in: a value saved for one setting opens for no other."""
    nonce = secrets.token_bytes(12)
    sealed = AESGCM(key).encrypt(nonce, plain.encode(), purpose)
    return f"v1:{version}:{base64.urlsafe_b64encode(nonce + sealed).decode().rstrip('=')}"


def decrypt_secret(key: bytes, value: str, purpose: bytes = SECRET_PURPOSE) -> str:
    """For tests and checks; the worker does the same."""
    match = _SECRET.match(value)
    if match is None:
        raise ValueError("not a saved secret")
    raw = base64.urlsafe_b64decode(match[2] + "=" * (-len(match[2]) % 4))
    return AESGCM(key).decrypt(raw[:12], raw[12:], purpose).decode()


class MailChoice(BaseModel):
    model_config = ConfigDict(extra="forbid")

    provider: Literal["smtp", "resend"]
    email_from: str = Field(min_length=3, max_length=320)
    smtp_host: str = Field(default="", max_length=253)
    smtp_port: int = Field(default=587, ge=1, le=65535)
    smtp_username: str = Field(default="", max_length=320)
    smtp_security: Literal["starttls", "tls", "none"] = "starttls"
    # Empty: keep the saved one (same provider only).
    secret: str = Field(default="", max_length=1024)


class LastTest(BaseModel):
    state: str
    result_code: str | None
    to: str
    at: datetime


class MailView(BaseModel):
    # False: the installer's settings (compose.env) are in use.
    saved: bool
    provider: str | None
    email_from: str | None
    smtp_host: str
    smtp_port: int
    smtp_username: str
    smtp_security: str
    secret_saved: bool
    # Whether a password or key can be saved (the settings key file exists).
    key_ready: bool
    last_test: LastTest | None


class TestRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    to: str | None = Field(default=None, min_length=3, max_length=320)


def check(choice: MailChoice) -> MailChoice:
    """422 with a reason for anything the worker could not send with."""

    def refuse(detail: str) -> HTTPException:
        return HTTPException(status_code=status.HTTP_422_UNPROCESSABLE_CONTENT, detail=detail)

    sender = choice.email_from.strip()
    if any(c in sender for c in "\r\n") or "@" not in sender:
        raise refuse("email_from_invalid")
    if any(c in choice.secret for c in "\r\n"):
        raise refuse("secret_invalid")
    if choice.provider == "resend":
        return MailChoice(provider="resend", email_from=sender, secret=choice.secret.strip())
    host = choice.smtp_host.strip().lower()
    username = choice.smtp_username.strip()
    if not _HOST.match(host):
        raise refuse("smtp_host_invalid")
    if any(c in username for c in "\r\n"):
        raise refuse("smtp_username_invalid")
    # The password and every reset link cross this connection.
    if username and choice.smtp_security == "none":
        raise refuse("smtp_needs_tls")
    return choice.model_copy(
        update={"email_from": sender, "smtp_host": host, "smtp_username": username}
    )


def _factory(request: Request) -> SessionFactory:
    engine = getattr(request.app.state, "database_engine", None)
    if engine is None:
        raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE)
    return create_session_factory(engine)


def _key_ready(request: Request) -> bool:
    try:
        return load_key(request.app.state.settings) is not None
    except (OSError, ValueError):
        return False


@router.get("", response_model=MailView)
async def get_mail(request: Request, response: Response) -> MailView:
    await require_admin_session(request)
    async with _factory(request)() as session:
        row = await session.scalar(select(MailSettings))
        test = await session.scalar(
            select(EmailDelivery)
            .where(EmailDelivery.template_code == "mail_test")
            .order_by(EmailDelivery.created_at.desc())
            .limit(1)
        )
    apply_auth_response_headers(response)
    return MailView(
        saved=row is not None,
        provider=row.provider if row else None,
        email_from=row.email_from if row else None,
        smtp_host=row.smtp_host if row else "",
        smtp_port=row.smtp_port if row else 587,
        smtp_username=row.smtp_username if row else "",
        smtp_security=row.smtp_security if row else "starttls",
        secret_saved=bool(row and row.secret),
        key_ready=_key_ready(request),
        last_test=LastTest(
            state=test.state,
            result_code=test.result_code,
            to=test.recipient_address,
            at=test.created_at,
        )
        if test
        else None,
    )


@router.post("", status_code=status.HTTP_204_NO_CONTENT)
async def save_mail(choice: MailChoice, request: Request, response: Response) -> Response:
    """Step-up: whoever sets this receives every reset link."""

    principal = await authorize_admin_mutation(request, allowed_roles=_ROLES, require_step_up=True)
    choice = check(choice)
    settings: Settings = request.app.state.settings
    async with _factory(request)() as session:
        row = await session.scalar(select(MailSettings).with_for_update())
        secret: str | None
        if choice.secret:
            try:
                key = load_key(settings)
            except (OSError, ValueError):
                key = None
            if key is None:
                raise HTTPException(
                    status_code=status.HTTP_409_CONFLICT, detail="settings_key_missing"
                )
            secret = encrypt_secret(key, settings.settings_key_version, choice.secret)
        elif row is not None and row.provider == choice.provider:
            secret = row.secret
        else:
            secret = None
        needs = choice.provider == "resend" or bool(choice.smtp_username)
        if needs and not secret:
            raise HTTPException(
                status_code=status.HTTP_422_UNPROCESSABLE_CONTENT, detail="secret_required"
            )
        if choice.provider == "smtp" and not choice.smtp_username:
            secret = None
        values = {
            "provider": choice.provider,
            "email_from": choice.email_from,
            "smtp_host": choice.smtp_host,
            "smtp_port": choice.smtp_port,
            "smtp_username": choice.smtp_username,
            "smtp_security": choice.smtp_security,
            "secret": secret,
            "updated_by_admin_id": principal.admin_id,
        }
        if row is None:
            session.add(MailSettings(id=uuid4(), singleton=True, **values))
        else:
            for name, value in values.items():
                setattr(row, name, value)
        _audit(session, principal.admin_id, "mail_settings_saved")
        await session.commit()
    apply_auth_response_headers(response)
    return Response(status_code=status.HTTP_204_NO_CONTENT, headers=dict(response.headers))


@router.post("/reset", status_code=status.HTTP_204_NO_CONTENT)
async def reset_mail(request: Request, response: Response) -> Response:
    """Back to the installer's settings; the saved secret is deleted."""

    principal = await authorize_admin_mutation(request, allowed_roles=_ROLES, require_step_up=True)
    async with _factory(request)() as session:
        await session.execute(delete(MailSettings))
        _audit(session, principal.admin_id, "mail_settings_reset")
        await session.commit()
    apply_auth_response_headers(response)
    return Response(status_code=status.HTTP_204_NO_CONTENT, headers=dict(response.headers))


@router.post("/test", status_code=status.HTTP_202_ACCEPTED)
async def send_test(payload: TestRequest, request: Request, response: Response) -> Response:
    """Queues one email the way every other goes; GET shows how it went."""

    principal = await authorize_admin_mutation(request, allowed_roles=_ROLES)
    redis = getattr(request.app.state, "redis_client", None)
    if redis is None:
        raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE)
    async with _factory(request)() as session:
        admin = await session.get(AdminUser, principal.admin_id)
        to = (payload.to or (admin.email if admin else "")).strip()
        if "@" not in to or any(c in to for c in "\r\n ,;"):
            raise HTTPException(
                status_code=status.HTTP_422_UNPROCESSABLE_CONTENT, detail="recipient_invalid"
            )
        delivery_id = uuid4()
        session.add(
            EmailDelivery(
                id=delivery_id,
                deduplication_key=uuid4(),
                template_code="mail_test",
                recipient_address=to,
                subject_kind="admin",
                subject_id=principal.admin_id,
                state="pending",
                attempt_count=0,
                available_at=datetime.now(UTC),
            )
        )
        _audit(session, principal.admin_id, "mail_test_queued")
        await session.commit()
    try:
        await stage_email_payload(
            cast(EmailOutboxRedisClient, redis),
            delivery_id=delivery_id,
            payload={"template_code": "mail_test"},
            ttl_seconds=_TEST_PAYLOAD_TTL_SECONDS,
        )
    except EmailOutboxUnavailable as error:
        raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE) from error
    apply_auth_response_headers(response)
    return Response(
        content=json.dumps({"to": to}),
        media_type="application/json",
        status_code=status.HTTP_202_ACCEPTED,
        headers=dict(response.headers),
    )


def _audit(session: "AsyncSession", admin_id: UUID, reason: str) -> None:
    add_audit_event(
        session,
        actor_kind="admin",
        actor_id=admin_id,
        target_kind="setting",
        target_id=admin_id,
        event_code="setting_changed",
        outcome="succeeded",
        request_id=uuid4(),
        reason_code=reason,
    )
