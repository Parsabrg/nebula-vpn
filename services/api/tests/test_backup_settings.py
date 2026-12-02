"""Off-site backups from the admin panel, and what backup.sh is handed."""

import asyncio
import json
import os
import secrets
from pathlib import Path
from typing import cast
from uuid import UUID, uuid4

import pytest
from cryptography.exceptions import InvalidTag
from fastapi import FastAPI, HTTPException
from fastapi.testclient import TestClient
from sqlalchemy import text

from nebula_api.auth.admin_service import AdminAuthService, AdminPrincipal
from nebula_api.auth.http import install_auth_http_safeguards
from nebula_api.backup_settings import BackupChoice, check, for_backup, router
from nebula_api.db.engine import create_session_factory
from nebula_api.models.types import AdminRole
from nebula_api.settings import Settings

ORIGIN = "http://localhost:3000"
HEADERS = {"Origin": ORIGIN, "X-CSRF-Token": "v1.csrf-canary"}
PLAIN = "app-key"
B2 = {
    "offsite": True,
    "bucket": "nebula-backups",
    "endpoint": "https://s3.eu-central-003.backblazeb2.com/",
    "key_id": "003abc",
}


def _reason(choice: dict[str, object]) -> str | None:
    try:
        check(BackupChoice.model_validate(choice))
    except HTTPException as error:
        return str(error.detail)
    return None


def test_only_what_backup_sh_can_upload_with_is_accepted() -> None:
    assert _reason(B2) is None
    assert _reason({**B2, "bucket": "No_Caps"}) == "bucket_invalid"
    assert _reason({**B2, "endpoint": "http://s3.example.org"}) == "endpoint_invalid"
    assert _reason({**B2, "endpoint": "https://s3.example.org/path"}) == "endpoint_invalid"
    assert _reason({**B2, "endpoint": "https://s3.example.org:9000"}) is None
    assert _reason({**B2, "key_id": "a b"}) == "key_id_invalid"
    assert _reason({**B2, "secret": "with space"}) == "secret_invalid"
    # Off: nothing else is kept.
    off = check(BackupChoice.model_validate({**B2, "offsite": False, "secret": "x"}))
    assert off == BackupChoice(offsite=False)
    assert check(BackupChoice.model_validate(B2)).endpoint == (
        "https://s3.eu-central-003.backblazeb2.com"
    )


class _Auth:
    def __init__(self, admin_id: UUID, role: AdminRole = AdminRole.OWNER) -> None:
        self.admin_id, self.role = admin_id, role

    async def principal(self, _token: str) -> AdminPrincipal:
        return AdminPrincipal(self.admin_id, uuid4(), self.role, True, "totp")

    async def validate_and_rotate_csrf(self, _s: str, _c: str) -> str:
        return "v1.csrf-replacement"


@pytest.mark.skipif(
    not os.environ.get("NEBULA_DATABASE_URL"), reason="PostgreSQL is not configured"
)
def test_saved_and_handed_to_backup_sh(tmp_path: Path) -> None:
    from nebula_api.db.engine import create_database_engine

    engine = create_database_engine(os.environ["NEBULA_DATABASE_URL"])
    key_file = tmp_path / "settings_encryption_key"
    key_file.write_bytes(secrets.token_bytes(32))
    settings = Settings(env="test", settings_encryption_key_file=key_file)
    admin_id = uuid4()
    factory = create_session_factory(engine)

    def client(role: AdminRole, the_settings: Settings = settings) -> TestClient:
        app = FastAPI()
        app.state.settings = the_settings
        app.state.admin_auth_service = cast(AdminAuthService, _Auth(admin_id, role))
        app.state.database_engine = engine
        install_auth_http_safeguards(app, the_settings)
        app.include_router(router)
        c = TestClient(app)
        c.cookies.set(the_settings.admin_cookie_name, "v1.session-canary")
        c.cookies.set(the_settings.admin_csrf_cookie_name, "v1.csrf-canary")
        return c

    def post(body: object, path: str = "", role: AdminRole = AdminRole.OWNER) -> object:
        with client(role) as c:
            answer = c.post(f"/v1/admin/backups{path}", json=body, headers=HEADERS)
            return answer.json()["detail"] if answer.status_code == 422 else answer.status_code

    def view() -> dict[str, object]:
        with client(AdminRole.OWNER) as c:
            return cast(dict[str, object], c.get("/v1/admin/backups").json())

    async def run(sql: str, **values: object) -> None:
        async with engine.begin() as connection:
            await connection.execute(text(sql), values)

    def handed() -> dict[str, object]:
        return cast(dict[str, object], json.loads(asyncio.run(for_backup(settings, factory))))

    asyncio.run(run("DELETE FROM backup_settings"))
    asyncio.run(
        run(
            "INSERT INTO admin_users (id, email, email_normalized, password_hash, role, state) "
            "VALUES (:id, :e, :e, 'backup-test-hash', 'owner', 'active')",
            id=admin_id,
            e=f"{admin_id.hex[:8]}@example.org",
        )
    )
    try:
        first = view()
        assert (first["saved"], first["offsite"], first["key_ready"]) == (False, None, True)
        assert handed() == {"saved": False}
        # Owners only: whoever holds the bucket keeps every backup.
        assert post(B2 | {"secret": "s"}, role=AdminRole.OPERATOR) == 403
        assert post(B2) == "secret_required"
        assert post(B2 | {"secret": "app-key"}) == 204
        saved = view()
        assert (saved["offsite"], saved["secret_saved"], saved["bucket"]) == (
            True,
            True,
            "nebula-backups",
        )
        assert "app-key" not in json.dumps(saved)
        assert handed()["secret"] == PLAIN
        # The same key ID keeps its secret; another needs its own.
        assert post(B2 | {"bucket": "other-bucket"}) == 204
        assert handed()["secret"] == PLAIN
        assert post(B2 | {"key_id": "004xyz"}) == "secret_required"
        # Without a settings key, no secret can be saved.
        with client(AdminRole.OWNER, Settings(env="test")) as c:
            answer = c.post("/v1/admin/backups", json=B2 | {"secret": "k"}, headers=HEADERS)
            assert answer.status_code == 409
        assert post({"offsite": False}) == 204
        assert handed() == {
            "saved": True,
            "offsite": False,
            "bucket": "",
            "endpoint": "",
            "key_id": "",
            "secret": "",
        }
        assert post({}, "/reset") == 204
        assert view()["saved"] is False
        # A sealed key opens only with its key file.
        assert post(B2 | {"secret": "app-key"}) == 204
        with pytest.raises(ValueError):
            asyncio.run(for_backup(Settings(env="test"), factory))
    finally:
        asyncio.run(run("DELETE FROM backup_settings"))
        asyncio.run(run("DELETE FROM admin_users WHERE id = :id", id=admin_id))
        asyncio.run(engine.dispose())


def test_no_database_or_key_is_said_plainly(tmp_path: Path) -> None:
    from types import SimpleNamespace

    from nebula_api import alert_settings, backup_settings, mail_settings

    no_engine = cast(object, SimpleNamespace(app=SimpleNamespace(state=SimpleNamespace())))
    for module in (backup_settings, alert_settings, mail_settings):
        with pytest.raises(HTTPException) as refused:
            module._factory(no_engine)
        assert refused.value.status_code == 503
    short = tmp_path / "short"
    short.write_bytes(b"too short")
    assert backup_settings._key(Settings(env="test", settings_encryption_key_file=short)) is None
    assert (
        backup_settings._key(Settings(env="test", settings_encryption_key_file=tmp_path / "none"))
        is None
    )
    with pytest.raises(ValueError):
        mail_settings.decrypt_secret(secrets.token_bytes(32), "not sealed")
    # A value sealed for email does not open as the bucket's key.
    key = secrets.token_bytes(32)
    sealed = mail_settings.encrypt_secret(key, 1, "pw")
    with pytest.raises(InvalidTag):
        mail_settings.decrypt_secret(key, sealed, backup_settings.SECRET_PURPOSE)
