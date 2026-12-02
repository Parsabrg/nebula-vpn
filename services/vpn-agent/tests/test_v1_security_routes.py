"""Security findings for the control plane, and the panel's alert settings."""

import os
import smtplib
from collections.abc import Iterator
from datetime import UTC, datetime
from email.message import EmailMessage
from pathlib import Path, PurePosixPath
from typing import Any, ClassVar

import pytest
from fastapi.testclient import TestClient

from nebula_agent import healthcheck, security_check
from nebula_agent.alerting import Mailer, SmtpMailer
from nebula_agent.api.v1_security import (
    Finding,
    read_findings,
    saved_traffic_limit,
    write_findings,
)
from nebula_agent.drivers.fake import FakeXrayRunner
from nebula_agent.ledger import OperationLedger
from nebula_agent.main import create_app
from nebula_agent.settings import Settings

NOW = datetime(2026, 12, 2, 12, 0, tzinfo=UTC)


@pytest.fixture
def alerts(tmp_path: Path) -> Path:
    return tmp_path / "alerts"


@pytest.fixture
def client(tmp_path: Path, alerts: Path) -> Iterator[TestClient]:
    settings = Settings(env="test", alerts_dir=PurePosixPath(str(alerts)))
    ledger = OperationLedger(PurePosixPath(str(tmp_path / "ledger.jsonl")), 100)
    app = create_app(settings, xray_driver=FakeXrayRunner(), ledger=ledger)
    with TestClient(app) as test_client:
        yield test_client


def test_findings_are_handed_over_and_the_limit_is_kept(client: TestClient, alerts: Path) -> None:
    # Nothing checked yet: nothing to report, and no limit given changes nothing.
    first = client.post("/v1/security", json={}).json()
    assert first == {"checked_at": None, "findings": []}
    assert not (alerts / "settings.json").exists()

    old_umask = os.umask(0o077)  # as under the systemd units
    try:
        write_findings(alerts / "findings.json", [Finding(summary="traffic", detail="d")], NOW)
    finally:
        os.umask(old_umask)
    if os.name != "nt":
        assert (alerts / "findings.json").stat().st_mode & 0o777 == 0o640
    answer = client.post("/v1/security", json={"traffic_gb_per_day": 50}).json()
    assert answer["findings"] == [{"summary": "traffic", "detail": "d"}]
    assert datetime.fromisoformat(answer["checked_at"]) == NOW
    assert saved_traffic_limit(alerts / "settings.json") == 50
    # 0 is a limit too (off); a negative one is refused.
    client.post("/v1/security", json={"traffic_gb_per_day": 0})
    assert saved_traffic_limit(alerts / "settings.json") == 0
    assert client.post("/v1/security", json={"traffic_gb_per_day": -1}).status_code == 422


def test_unreadable_files_mean_nothing_known(tmp_path: Path) -> None:
    bad = tmp_path / "x.json"
    bad.write_text("{not json", encoding="utf-8")
    assert read_findings(bad).checked_at is None
    assert saved_traffic_limit(bad) is None
    bad.write_text('{"traffic_gb_per_day": "a lot"}', encoding="utf-8")
    assert saved_traffic_limit(bad) is None


def test_the_health_check_uses_the_panels_limit_and_saves_what_it_found(
    alerts: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    alerts.mkdir()
    (alerts / "settings.json").write_text('{"traffic_gb_per_day": 7}', encoding="utf-8")
    used: list[int] = []

    def traffic(_state: Path, _now: datetime, limit: int, _current: int) -> list[Any]:
        used.append(limit)
        return [security_check.Finding("too much traffic", "x")]

    monkeypatch.setattr(security_check, "check_open_doors", lambda: [])
    monkeypatch.setattr(security_check, "check_ssh_passwords", lambda: [])
    monkeypatch.setattr(security_check, "check_traffic", traffic)
    monkeypatch.setattr(healthcheck, "_interface_bytes", lambda: 1)
    settings = Settings(env="test", alerts_dir=PurePosixPath(str(alerts)))
    problems = healthcheck.check_security(settings, NOW)
    assert used == [7]
    assert [p.subject for p in problems] == ["too much traffic"]
    assert read_findings(alerts / "findings.json").findings[0].summary == "too much traffic"
    # Without a limit from the panel, agent.env's.
    (alerts / "settings.json").unlink()
    healthcheck.check_security(settings, NOW)
    assert used[-1] == settings.alert_traffic_gb_per_day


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


def test_the_panels_email_and_recipient_are_used(monkeypatch: pytest.MonkeyPatch) -> None:
    _FakeSmtp.made = []
    monkeypatch.setattr(smtplib, "SMTP", _FakeSmtp)
    monkeypatch.setattr(smtplib, "SMTP_SSL", _FakeSmtp)
    settings = Settings(env="test", alert_recipient="old@example.org", alert_sender="s@example.org")
    smtp = {
        "provider": "smtp",
        "sender": "Nebula <p@example.org>",
        "smtp_host": "smtp.example.org",
        "smtp_port": 587,
        "smtp_username": "p@example.org",
        "smtp_security": "starttls",
        "secret": "panel-pass",
    }
    mailer = healthcheck.panel_mailer(settings, {"alert_email": "new@example.org", "mail": smtp})
    assert isinstance(mailer, SmtpMailer) and mailer.recipient == "new@example.org"
    mailer.send(subject="s", body="b")
    assert _FakeSmtp.made[0].started_tls
    assert _FakeSmtp.made[0].logged_in == ("p@example.org", "panel-pass")

    resend = healthcheck.panel_mailer(
        settings,
        {"alert_email": None, "mail": {"provider": "resend", "sender": "x", "secret": "k"}},
    )
    assert isinstance(resend, Mailer) and resend.recipient == "old@example.org"
    # No panel answer (a joined server, or the API down): agent.env's.
    assert healthcheck.panel_mailer(Settings(env="test"), None) is None
    # The panel's recipient with agent.env's way of sending.
    assert (
        healthcheck.panel_mailer(
            Settings(env="test"), {"alert_email": "a@example.org", "mail": None}
        )
        is None
    )


def test_the_panels_settings_are_read_from_the_api_container(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import subprocess

    answers = iter(
        [
            subprocess.CompletedProcess([], 0, '{"alert_email": "off"}', ""),
            subprocess.CompletedProcess([], 0, "not json", ""),
            subprocess.CompletedProcess([], 1, "", "no such container"),
            None,
        ]
    )
    monkeypatch.setattr(healthcheck, "_run", lambda *_a, **_k: next(answers))
    assert healthcheck.panel_alert_settings() == {"alert_email": "off"}
    assert healthcheck.panel_alert_settings() is None
    assert healthcheck.panel_alert_settings() is None
    assert healthcheck.panel_alert_settings() is None


def test_a_joined_servers_check_only_saves_findings(
    alerts: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    monkeypatch.setenv("NEBULA_ALERTS_DIR", str(alerts))
    monkeypatch.setattr(
        healthcheck,
        "get_settings",
        lambda: Settings(env="test", alerts_dir=PurePosixPath(str(alerts))),
    )
    monkeypatch.setattr(
        healthcheck, "check_security", lambda _s, _n: [healthcheck.Problem("open door", "d")]
    )
    healthcheck.security_main()
    assert "[FINDING] open door" in capsys.readouterr().err
    monkeypatch.setattr(healthcheck, "check_security", lambda _s, _n: [])
    healthcheck.security_main()
    assert "no security findings" in capsys.readouterr().out
