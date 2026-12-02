"""Off-site backups from the admin panel: an S3-compatible bucket (Backblaze B2
or any other) the nightly backup is copied to, or none.

Saved here, it overrides the installer's NEBULA_BACKUP_B2_* in backup.env:
backup.sh reads it with `nebula-api backup-settings` and falls back to
backup.env when nothing is saved or the API cannot be asked. The bucket's
secret key is sealed like the email password (mail_settings.py), under its
own purpose; the panel only learns whether one is saved. Backups are
encrypted to the operator's age key before they leave, so the bucket's
holder cannot read them either way.
"""

import json
import re
from datetime import datetime
from typing import Annotated
from uuid import UUID, uuid4

from fastapi import APIRouter, HTTPException, Request, Response, status
from pydantic import BaseModel, ConfigDict, Field, StringConstraints
from sqlalchemy import delete, select, text
from sqlalchemy.ext.asyncio import AsyncSession

from nebula_api.auth.admin_authorization import authorize_admin_mutation, require_admin_session
from nebula_api.auth.audit import add_audit_event
from nebula_api.auth.http import apply_auth_response_headers
from nebula_api.db.engine import SessionFactory, create_session_factory
from nebula_api.mail_settings import decrypt_secret, encrypt_secret, load_key
from nebula_api.models.operations import BackupSettings
from nebula_api.models.types import AdminRole
from nebula_api.settings import Settings

SECRET_PURPOSE = b"nebula:backup-secret:v1"
_LABEL = r"[A-Za-z0-9]([A-Za-z0-9-]{0,62}[A-Za-z0-9])?"
_ENDPOINT = re.compile(rf"^https://(?=.{{1,253}}(:|$)){_LABEL}(\.{_LABEL})+(:[0-9]{{1,5}})?$")
_BUCKET = re.compile(r"^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$")
_KEY_ID = re.compile(r"^[A-Za-z0-9+/=_-]{1,128}$")
_SECRET = re.compile(r"^[!-~]{1,256}$")

router = APIRouter(prefix="/v1/admin/backups", tags=["admin-backups"])
# Owners only: whoever holds the bucket keeps every backup (encrypted).
_ROLES = frozenset({AdminRole.OWNER})

Trimmed = Annotated[str, StringConstraints(strip_whitespace=True)]


class BackupChoice(BaseModel):
    model_config = ConfigDict(extra="forbid")

    offsite: bool
    bucket: Trimmed = Field(default="", max_length=63)
    endpoint: Trimmed = Field(default="", max_length=300)
    key_id: Trimmed = Field(default="", max_length=128)
    # Empty: keep the saved one.
    secret: str = Field(default="", max_length=256)


class BackupView(BaseModel):
    # False: the installer's settings (backup.env) are in use.
    saved: bool
    offsite: bool | None
    bucket: str
    endpoint: str
    key_id: str
    secret_saved: bool
    # Whether a secret key can be saved (the settings key file exists).
    key_ready: bool
    last_backup: datetime | None
    last_offsite: datetime | None


def _refuse(detail: str) -> HTTPException:
    return HTTPException(status_code=status.HTTP_422_UNPROCESSABLE_CONTENT, detail=detail)


def check(choice: BackupChoice) -> BackupChoice:
    """422 with a reason for anything backup.sh could not upload with."""

    if not choice.offsite:
        return BackupChoice(offsite=False)
    if not _BUCKET.match(choice.bucket):
        raise _refuse("bucket_invalid")
    endpoint = choice.endpoint.rstrip("/").lower()
    if not _ENDPOINT.match(endpoint):
        raise _refuse("endpoint_invalid")
    if not _KEY_ID.match(choice.key_id):
        raise _refuse("key_id_invalid")
    if choice.secret and not _SECRET.match(choice.secret):
        raise _refuse("secret_invalid")
    return choice.model_copy(update={"endpoint": endpoint})


def _factory(request: Request) -> SessionFactory:
    engine = getattr(request.app.state, "database_engine", None)
    if engine is None:
        raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE)
    return create_session_factory(engine)


def _key(settings: Settings) -> bytes | None:
    try:
        return load_key(settings)
    except (OSError, ValueError):
        return None


@router.get("", response_model=BackupView)
async def get_backups(request: Request, response: Response) -> BackupView:
    await require_admin_session(request)
    async with _factory(request)() as session:
        row = await session.scalar(select(BackupSettings))
        last = (
            await session.execute(
                text(
                    "select max(recorded_at) filter (where reason_code = 'backup_completed'), "
                    "max(recorded_at) filter (where reason_code = 'backup_offsite_completed') "
                    "from audit_logs where reason_code in "
                    "('backup_completed', 'backup_offsite_completed')"
                )
            )
        ).one()
    apply_auth_response_headers(response)
    return BackupView(
        saved=row is not None,
        offsite=row.offsite if row else None,
        bucket=row.bucket if row else "",
        endpoint=row.endpoint if row else "",
        key_id=row.key_id if row else "",
        secret_saved=bool(row and row.secret),
        key_ready=_key(request.app.state.settings) is not None,
        last_backup=last[0],
        last_offsite=last[1],
    )


@router.post("", status_code=status.HTTP_204_NO_CONTENT)
async def save_backups(choice: BackupChoice, request: Request, response: Response) -> Response:
    """Step-up: this decides where every backup goes, or that none leaves."""

    principal = await authorize_admin_mutation(request, allowed_roles=_ROLES, require_step_up=True)
    choice = check(choice)
    settings: Settings = request.app.state.settings
    async with _factory(request)() as session:
        row = await session.scalar(select(BackupSettings).with_for_update())
        secret: str | None = None
        if choice.secret:
            key = _key(settings)
            if key is None:
                raise HTTPException(
                    status_code=status.HTTP_409_CONFLICT, detail="settings_key_missing"
                )
            secret = encrypt_secret(
                key, settings.settings_key_version, choice.secret, SECRET_PURPOSE
            )
        elif choice.offsite and row is not None and row.key_id == choice.key_id:
            # The same key ID keeps its secret; a new one needs its own.
            secret = row.secret
        if choice.offsite and not secret:
            raise _refuse("secret_required")
        values = {
            "offsite": choice.offsite,
            "bucket": choice.bucket,
            "endpoint": choice.endpoint,
            "key_id": choice.key_id,
            "secret": secret,
            "updated_by_admin_id": principal.admin_id,
        }
        if row is None:
            session.add(BackupSettings(id=uuid4(), singleton=True, **values))
        else:
            for name, value in values.items():
                setattr(row, name, value)
        _audit(session, principal.admin_id, "backup_settings_saved")
        await session.commit()
    apply_auth_response_headers(response)
    return Response(status_code=status.HTTP_204_NO_CONTENT, headers=dict(response.headers))


@router.post("/reset", status_code=status.HTTP_204_NO_CONTENT)
async def reset_backups(request: Request, response: Response) -> Response:
    """Back to the installer's settings; the saved secret is deleted."""

    principal = await authorize_admin_mutation(request, allowed_roles=_ROLES, require_step_up=True)
    async with _factory(request)() as session:
        await session.execute(delete(BackupSettings))
        _audit(session, principal.admin_id, "backup_settings_reset")
        await session.commit()
    apply_auth_response_headers(response)
    return Response(status_code=status.HTTP_204_NO_CONTENT, headers=dict(response.headers))


async def for_backup(settings: Settings, factory: SessionFactory) -> str:
    """JSON for backup.sh: {"saved": false} for the installer's settings, or
    the saved choice with its secret key decrypted. Printed only to root on
    this server through `docker exec`, which can read the key file anyway."""

    async with factory() as session:
        row = await session.scalar(select(BackupSettings))
    if row is None:
        return json.dumps({"saved": False})
    secret = ""
    if row.secret:
        key = load_key(settings)
        if key is None:
            raise ValueError("no settings key to open the saved bucket key")
        secret = decrypt_secret(key, row.secret, SECRET_PURPOSE)
    return json.dumps(
        {
            "saved": True,
            "offsite": row.offsite,
            "bucket": row.bucket,
            "endpoint": row.endpoint,
            "key_id": row.key_id,
            "secret": secret,
        }
    )


def _audit(session: AsyncSession, admin_id: UUID, reason: str) -> None:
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
