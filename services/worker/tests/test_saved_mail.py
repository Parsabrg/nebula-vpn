"""Email settings saved in the admin panel override the installer's."""

import asyncio
import base64
import secrets
from pathlib import Path
from typing import cast

import pytest
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from sqlalchemy.ext.asyncio import AsyncEngine

from nebula_worker.adapters.resend import ResendAdapter
from nebula_worker.adapters.smtp import SmtpAdapter
from nebula_worker.main import build_adapter
from nebula_worker.saved_mail import (
    SECRET_PURPOSE,
    SavedMailError,
    apply,
    decrypt_secret,
    effective,
)
from nebula_worker.settings import Settings
from nebula_worker.templates import render


def seal(key: bytes, plain: str, version: int = 1) -> str:
    """The API's encrypt_secret (nebula_api/mail_settings.py), byte for byte."""
    nonce = secrets.token_bytes(12)
    sealed = AESGCM(key).encrypt(nonce, plain.encode(), SECRET_PURPOSE)
    return f"v1:{version}:{base64.urlsafe_b64encode(nonce + sealed).decode().rstrip('=')}"


@pytest.fixture
def key_file(tmp_path: Path) -> Path:
    path = tmp_path / "settings_encryption_key"
    path.write_bytes(secrets.token_bytes(32))
    return path


def test_no_row_keeps_the_installers_settings() -> None:
    settings = Settings(env="test")
    assert apply(settings, None) is settings


def test_a_saved_smtp_row_replaces_host_tls_and_password(key_file: Path) -> None:
    settings = Settings(env="test", settings_encryption_key_file=key_file)
    secret = seal(key_file.read_bytes(), "app-password")
    row = (
        "smtp",
        "Nebula <a@example.org>",
        "smtp.example.org",
        465,
        "a@example.org",
        "tls",
        secret,
    )
    saved = apply(settings, row)
    assert (saved.email_from, saved.smtp_host, saved.smtp_port) == (
        "Nebula <a@example.org>",
        "smtp.example.org",
        465,
    )
    assert saved.smtp_implicit_tls and not saved.smtp_starttls
    assert saved.smtp_password == "app-password"  # noqa: S105 -- a test value
    assert "app-password" not in repr(saved)
    assert isinstance(build_adapter(saved), SmtpAdapter)


def test_a_saved_resend_row_gives_its_key(key_file: Path) -> None:
    settings = Settings(env="test", settings_encryption_key_file=key_file)
    row = (
        "resend",
        "Nebula <a@example.org>",
        "",
        587,
        "",
        "starttls",
        seal(key_file.read_bytes(), "re_123"),
    )
    saved = apply(settings, row)
    assert saved.resend_api_key == "re_123"
    assert isinstance(build_adapter(saved), ResendAdapter)


def test_a_secret_needs_the_right_key(key_file: Path, tmp_path: Path) -> None:
    row = ("resend", "a@example.org", "", 587, "", "starttls", seal(secrets.token_bytes(32), "x"))
    with pytest.raises(SavedMailError):
        apply(Settings(env="test", settings_encryption_key_file=key_file), row)
    with pytest.raises(SavedMailError):
        apply(Settings(env="test"), row)
    with pytest.raises(SavedMailError):
        decrypt_secret(key_file.read_bytes(), "plain-text")


class _Result:
    def __init__(self, row: tuple[object, ...] | None) -> None:
        self._row = row

    def first(self) -> tuple[object, ...] | None:
        return self._row


class _Connection:
    def __init__(self, row: tuple[object, ...] | None, fail: bool) -> None:
        self._row, self._fail = row, fail

    async def __aenter__(self) -> "_Connection":
        if self._fail:
            raise OSError("database down")
        return self

    async def __aexit__(self, *_: object) -> None:
        return None

    async def execute(self, _statement: object) -> _Result:
        return _Result(self._row)


class _Engine:
    def __init__(self, row: tuple[object, ...] | None = None, fail: bool = False) -> None:
        self._row, self._fail = row, fail

    def connect(self) -> _Connection:
        return _Connection(self._row, self._fail)


def test_effective_falls_back_to_the_installers_settings_on_any_problem(key_file: Path) -> None:
    settings = Settings(env="test", settings_encryption_key_file=key_file)
    unreadable = ("resend", "a@example.org", "", 587, "", "starttls", "v1:1:AAAA")
    for engine in (_Engine(fail=True), _Engine(unreadable), _Engine(None)):
        assert asyncio.run(effective(cast(AsyncEngine, engine), settings)) == settings
    good = ("smtp", "a@example.org", "mail.example.org", 587, "", "none", None)
    assert asyncio.run(effective(cast(AsyncEngine, _Engine(good)), settings)).smtp_host == (
        "mail.example.org"
    )


def test_the_test_email_needs_no_payload() -> None:
    rendered = render("mail_test", {})
    assert rendered.subject == "Nebula: email works"
    assert "admin panel" in rendered.body
    assert rendered.html is not None
