"""Alerts through the deployment's own SMTP server, and which sender is used."""

import smtplib
from email.message import EmailMessage
from pathlib import Path, PurePosixPath
from typing import Any, ClassVar

import pytest

from nebula_agent.alerting import AlertNotSent, Mailer, SmtpMailer, mailer_for
from nebula_agent.settings import Settings


class _FakeSmtp:
    made: ClassVar[list["_FakeSmtp"]] = []

    def __init__(self, host: str, port: int, **_kwargs: Any) -> None:
        self.host, self.port = host, port
        self.started_tls = False
        self.logged_in: tuple[str, str] | None = None
        self.sent: list[EmailMessage] = []
        _FakeSmtp.made.append(self)

    def __enter__(self) -> "_FakeSmtp":
        return self

    def __exit__(self, *_args: object) -> None:
        return None

    def starttls(self, **_kwargs: object) -> None:
        self.started_tls = True

    def login(self, username: str, password: str) -> None:
        self.logged_in = (username, password)

    def send_message(self, message: EmailMessage) -> None:
        self.sent.append(message)


@pytest.fixture(autouse=True)
def fake_smtp(monkeypatch: pytest.MonkeyPatch) -> None:
    _FakeSmtp.made = []
    monkeypatch.setattr(smtplib, "SMTP", _FakeSmtp)
    monkeypatch.setattr(smtplib, "SMTP_SSL", _FakeSmtp)


def _smtp(tmp_path: Path, port: int) -> SmtpMailer:
    password = tmp_path / "smtp_password"
    password.write_text("secret\n", encoding="utf-8")
    return SmtpMailer(
        host="smtp.example.org",
        port=port,
        username="alerts@example.org",
        password_file=password,
        sender="Nebula <alerts@example.org>",
        recipient="admin@example.org",
    )


def test_port_587_starts_tls_logs_in_and_sends(tmp_path: Path) -> None:
    message_id = _smtp(tmp_path, 587).send(subject="[nebula] down", body="xray failed")

    smtp = _FakeSmtp.made[0]
    assert smtp.started_tls
    assert smtp.logged_in == ("alerts@example.org", "secret")
    assert smtp.sent[0]["Subject"] == "[nebula] down"
    assert smtp.sent[0]["To"] == "admin@example.org"
    assert "xray failed" in smtp.sent[0].get_content()
    assert message_id == smtp.sent[0]["Message-ID"]


def test_port_465_is_tls_from_the_start(tmp_path: Path) -> None:
    _smtp(tmp_path, 465).send(subject="s", body="b")

    assert not _FakeSmtp.made[0].started_tls


def test_a_refused_message_is_not_sent(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    def refuse(self: _FakeSmtp, message: EmailMessage) -> None:
        raise smtplib.SMTPRecipientsRefused({})

    monkeypatch.setattr(_FakeSmtp, "send_message", refuse)

    with pytest.raises(AlertNotSent, match=r"smtp\.example\.org"):
        _smtp(tmp_path, 587).send(subject="s", body="b")


def test_no_recipient_means_no_mailer() -> None:
    assert mailer_for(Settings(env="test")) is None


def test_smtp_is_chosen_when_its_host_is_set() -> None:
    settings = Settings(
        env="test",
        alert_recipient="admin@example.org",
        alert_sender="alerts@example.org",
        alert_smtp_host="smtp.example.org",
        alert_smtp_port=465,
        alert_smtp_password_file=PurePosixPath("/etc/nebula/secrets/smtp_password"),
    )

    mailer = mailer_for(settings)

    assert isinstance(mailer, SmtpMailer)
    assert (mailer.host, mailer.port) == ("smtp.example.org", 465)


def test_resend_is_used_without_an_smtp_host(tmp_path: Path) -> None:
    key = tmp_path / "resend_api_key"
    key.write_text("re_key", encoding="utf-8")
    settings = Settings(
        env="test",
        alert_recipient="admin@example.org",
        alert_sender="alerts@example.org",
        alert_api_key_file=PurePosixPath(key.as_posix()),
    )

    assert isinstance(mailer_for(settings), Mailer)


def test_a_sender_with_nowhere_to_send_through_means_no_mailer() -> None:
    settings = Settings(
        env="test", alert_recipient="admin@example.org", alert_sender="alerts@example.org"
    )

    assert mailer_for(settings) is None
