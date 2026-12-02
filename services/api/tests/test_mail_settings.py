"""Email settings from the admin panel: checks, the encrypted secret, and
(on PostgreSQL) save, keep, reset and the test email."""

import asyncio
import os
import secrets
from pathlib import Path
from typing import cast
from uuid import UUID, uuid4

import pytest
from fastapi import FastAPI, HTTPException
from fastapi.testclient import TestClient
from sqlalchemy import text

from nebula_api.auth.admin_service import AdminAuthService, AdminPrincipal
from nebula_api.auth.http import install_auth_http_safeguards
from nebula_api.mail_settings import (
    MailChoice,
    check,
    decrypt_secret,
    encrypt_secret,
    load_key,
    router,
)
from nebula_api.models.types import AdminRole
from nebula_api.settings import Settings

ORIGIN = "http://localhost:3000"
HEADERS = {"Origin": ORIGIN, "X-CSRF-Token": "v1.csrf-canary"}


def test_the_secret_is_sealed_with_a_fresh_nonce_and_opens_only_with_its_key() -> None:
    key = secrets.token_bytes(32)
    plain = "a long test password value"
    one, two = encrypt_secret(key, 3, plain), encrypt_secret(key, 3, plain)
    assert one != two and one.startswith("v1:3:") and plain not in one
    assert decrypt_secret(key, one) == plain
    with pytest.raises(Exception):  # noqa: B017 -- cryptography's InvalidTag
        decrypt_secret(secrets.token_bytes(32), one)


def test_the_key_file_must_be_32_bytes(tmp_path: Path) -> None:
    assert load_key(Settings(env="test")) is None
    short = tmp_path / "k"
    short.write_bytes(b"x" * 16)
    with pytest.raises(ValueError):
        load_key(Settings(env="test", settings_encryption_key_file=short))


@pytest.mark.parametrize(
    ("change", "reason"),
    [
        ({"email_from": "no-at-sign"}, "email_from_invalid"),
        ({"email_from": "a@b.org\r\nBcc: x@y.org"}, "email_from_invalid"),
        ({"smtp_host": "bad host"}, "smtp_host_invalid"),
        ({"smtp_username": "me", "smtp_security": "none"}, "smtp_needs_tls"),
        ({"secret": "a\nb"}, "secret_invalid"),
    ],
)
def test_what_the_worker_could_not_send_with_is_refused(
    change: dict[str, object], reason: str
) -> None:
    base = {"provider": "smtp", "email_from": "Nebula <a@example.org>", "smtp_host": "smtp.x.org"}
    with pytest.raises(HTTPException) as refused:
        check(MailChoice.model_validate(base | change))
    assert refused.value.detail == reason


def test_values_are_trimmed_and_resend_drops_smtp_fields() -> None:
    smtp = check(
        MailChoice(
            provider="smtp",
            email_from=" Nebula <a@example.org> ",
            smtp_host=" SMTP.Example.org ",
            smtp_username=" a@example.org ",
        )
    )
    assert (smtp.email_from, smtp.smtp_host, smtp.smtp_username) == (
        "Nebula <a@example.org>",
        "smtp.example.org",
        "a@example.org",
    )
    resend = check(
        MailChoice(
            provider="resend",
            email_from="a@example.org",
            smtp_host="x.org",
            secret=" k ",  # noqa: S106 -- a test value
        )
    )
    assert (resend.smtp_host, resend.secret) == ("", "k")


class _Auth:
    def __init__(self, admin_id: UUID) -> None:
        self.admin_id = admin_id

    async def principal(self, _token: str) -> AdminPrincipal:
        return AdminPrincipal(self.admin_id, uuid4(), AdminRole.OWNER, True, "totp")

    async def validate_and_rotate_csrf(self, _s: str, _c: str) -> str:
        return "v1.csrf-replacement"


class _Redis:
    def __init__(self) -> None:
        self.staged: dict[str, str] = {}

    async def set(self, name: str, value: str, *, ex: int, nx: bool) -> object:
        self.staged[name] = value
        return True


@pytest.mark.skipif(
    not os.environ.get("NEBULA_DATABASE_URL"), reason="PostgreSQL is not configured"
)
def test_saved_kept_reset_and_tested_on_postgresql(tmp_path: Path) -> None:
    from nebula_api.db.engine import create_database_engine

    engine = create_database_engine(os.environ["NEBULA_DATABASE_URL"])
    key_file = tmp_path / "settings_encryption_key"
    key_file.write_bytes(secrets.token_bytes(32))
    admin_id = uuid4()
    settings = Settings(env="test", settings_encryption_key_file=key_file)
    redis = _Redis()

    def client() -> TestClient:
        app = FastAPI()
        app.state.settings = settings
        app.state.admin_auth_service = cast(AdminAuthService, _Auth(admin_id))
        app.state.database_engine = engine
        app.state.redis_client = redis
        install_auth_http_safeguards(app, settings)
        app.include_router(router)
        c = TestClient(app)
        c.cookies.set(settings.admin_cookie_name, "v1.session-canary")
        c.cookies.set(settings.admin_csrf_cookie_name, "v1.csrf-canary")
        return c

    def post(path: str, body: object) -> int:
        with client() as c:
            return c.post(path, json=body, headers=HEADERS).status_code

    def view() -> dict[str, object]:
        with client() as c:
            return cast(dict[str, object], c.get("/v1/admin/mail").json())

    smtp = {
        "provider": "smtp",
        "email_from": "Nebula <a@example.org>",
        "smtp_host": "smtp.example.org",
        "smtp_port": 465,
        "smtp_username": "a@example.org",
        "smtp_security": "tls",
    }

    async def stored() -> str | None:
        async with engine.connect() as connection:
            return cast(
                str | None,
                await connection.scalar(text("SELECT secret FROM mail_settings")),
            )

    async def setup() -> None:
        async with engine.begin() as connection:
            await connection.execute(text("DELETE FROM mail_settings"))
            await connection.execute(
                text(
                    "INSERT INTO admin_users (id, email, email_normalized, password_hash, role, "
                    "state) VALUES (:id, :e, :e, 'mail-test-hash', 'owner', 'active')"
                ),
                {"id": admin_id, "e": f"{admin_id.hex[:8]}@example.org"},
            )

    async def teardown() -> None:
        async with engine.begin() as connection:
            await connection.execute(text("DELETE FROM mail_settings"))
            await connection.execute(
                text("DELETE FROM email_deliveries WHERE subject_id = :id"), {"id": admin_id}
            )
            await connection.execute(
                text("DELETE FROM admin_users WHERE id = :id"), {"id": admin_id}
            )
        await engine.dispose()

    asyncio.run(setup())
    try:
        assert view()["saved"] is False
        # A username needs its password the first time.
        assert post("/v1/admin/mail", smtp) == 422
        assert post("/v1/admin/mail", smtp | {"secret": "app-password"}) == 204
        sealed = asyncio.run(stored())
        assert sealed is not None and "app-password" not in sealed
        assert decrypt_secret(key_file.read_bytes(), sealed) == "app-password"
        shown = view()
        assert (shown["saved"], shown["secret_saved"], shown["key_ready"]) == (True, True, True)
        assert "app-password" not in str(shown)
        # Saved again without a password: the saved one stays.
        assert post("/v1/admin/mail", smtp | {"smtp_port": 587, "smtp_security": "starttls"}) == 204
        assert asyncio.run(stored()) == sealed
        # Another provider never inherits it.
        assert post("/v1/admin/mail", {"provider": "resend", "email_from": "a@example.org"}) == 422
        # The test email goes through the outbox, to the admin by default.
        assert post("/v1/admin/mail/test", {}) == 202
        last = cast(dict[str, object], view()["last_test"])
        assert last["state"] == "pending" and str(last["to"]).endswith("@example.org")
        assert any('"mail_test"' in value for value in redis.staged.values())
        assert post("/v1/admin/mail/reset", {}) == 204
        assert view()["saved"] is False and asyncio.run(stored()) is None
        # Without the key file a password cannot be saved.
        settings = Settings(env="test")
        assert post("/v1/admin/mail", smtp | {"secret": "pw"}) == 409
    finally:
        asyncio.run(teardown())
