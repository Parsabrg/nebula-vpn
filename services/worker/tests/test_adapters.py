import asyncio
import http.client
import json
import smtplib
import ssl
import urllib.error
from email.message import Message
from io import BytesIO
from typing import Any
from unittest.mock import MagicMock, patch

import pytest

from nebula_worker.adapters.base import EmailSendError
from nebula_worker.adapters.resend import ResendAdapter
from nebula_worker.adapters.smtp import SmtpAdapter
from nebula_worker.settings import Settings


def test_smtp_adapter_sends_and_returns_a_message_id() -> None:
    settings = Settings(smtp_host="mailpit", smtp_port=1025)
    adapter = SmtpAdapter(settings)
    fake_smtp = MagicMock()
    fake_smtp.__enter__.return_value = fake_smtp
    fake_smtp.__exit__.return_value = False

    with patch("smtplib.SMTP", return_value=fake_smtp) as constructor:
        message_id = asyncio.run(
            adapter.send(to="user@example.com", subject="Subject", body="Body")
        )

    constructor.assert_called_once_with("mailpit", 1025, timeout=10)
    fake_smtp.send_message.assert_called_once()
    assert message_id.startswith("<") and message_id.endswith("@nebula-worker>")


def test_smtp_adapter_uses_starttls_and_login_when_configured(tmp_path: Any) -> None:
    password_file = tmp_path / "smtp_password"
    password_file.write_text("secret", encoding="utf-8")
    settings = Settings(
        smtp_starttls=True, smtp_username="worker", smtp_password_file=password_file
    )
    adapter = SmtpAdapter(settings)
    fake_smtp = MagicMock()
    fake_smtp.__enter__.return_value = fake_smtp
    fake_smtp.__exit__.return_value = False

    with patch("smtplib.SMTP", return_value=fake_smtp):
        asyncio.run(adapter.send(to="user@example.com", subject="Subject", body="Body"))

    fake_smtp.starttls.assert_called_once()
    fake_smtp.login.assert_called_once_with("worker", "secret")


def test_smtp_starttls_verifies_the_server_certificate() -> None:
    # smtplib's own default checks nothing: a reset link is an account.
    settings = Settings(smtp_starttls=True)
    fake_smtp = MagicMock()
    fake_smtp.__enter__.return_value = fake_smtp
    fake_smtp.__exit__.return_value = False

    with patch("smtplib.SMTP", return_value=fake_smtp):
        asyncio.run(SmtpAdapter(settings).send(to="u@example.com", subject="S", body="B"))

    context = fake_smtp.starttls.call_args.kwargs["context"]
    assert context.verify_mode == ssl.CERT_REQUIRED
    assert context.check_hostname is True


def test_smtp_port_465_uses_implicit_tls() -> None:
    settings = Settings(smtp_port=465, smtp_implicit_tls=True, smtp_starttls=True)
    fake_smtp = MagicMock()
    fake_smtp.__enter__.return_value = fake_smtp
    fake_smtp.__exit__.return_value = False

    with (
        patch("smtplib.SMTP_SSL", return_value=fake_smtp) as implicit,
        patch("smtplib.SMTP") as plain,
    ):
        asyncio.run(SmtpAdapter(settings).send(to="u@example.com", subject="S", body="B"))

    plain.assert_not_called()
    assert implicit.call_args.kwargs["context"].verify_mode == ssl.CERT_REQUIRED
    fake_smtp.starttls.assert_not_called()
    fake_smtp.send_message.assert_called_once()


def test_production_refuses_smtp_credentials_without_tls() -> None:
    with pytest.raises(ValueError, match="TLS"):
        Settings(env="production", smtp_username="worker", smtp_starttls=False)
    Settings(env="production", smtp_username="worker", smtp_starttls=True)
    Settings(env="production", smtp_username="worker", smtp_implicit_tls=True)


@pytest.mark.parametrize(
    ("error", "said"),
    [
        (smtplib.SMTPConnectError(421, "down"), "421 down"),
        (smtplib.SMTPAuthenticationError(535, b"5.7.8 Bad\r\n credentials"), "535 5.7.8 Bad cred"),
        (smtplib.SMTPRecipientsRefused({"user@example.com": (550, b"no user@example.com")}), "550"),
        (ConnectionRefusedError(111, "Connection refused"), "Connection refused"),
    ],
)
def test_smtp_adapter_says_why(error: Exception, said: str) -> None:
    with patch("smtplib.SMTP", side_effect=error), pytest.raises(EmailSendError) as raised:
        asyncio.run(SmtpAdapter(Settings()).send(to="user@example.com", subject="S", body="B"))

    assert said in str(raised.value)
    assert "user@example.com" not in str(raised.value)


def test_resend_adapter_sends_and_returns_provider_message_id(tmp_path: Any) -> None:
    key_file = tmp_path / "resend_api_key"
    key_file.write_text("re_canary", encoding="utf-8")
    settings = Settings(email_provider="resend", resend_api_key_file=key_file)
    adapter = ResendAdapter(settings)
    response = MagicMock()
    response.__enter__.return_value = response
    response.__exit__.return_value = False
    response.read.return_value = json.dumps({"id": "resend-message-id"}).encode("utf-8")

    with patch("urllib.request.urlopen", return_value=response):
        message_id = asyncio.run(
            adapter.send(to="user@example.com", subject="Subject", body="Body")
        )

    assert message_id == "resend-message-id"


def test_resend_adapter_sends_a_non_default_user_agent(tmp_path: Any) -> None:
    """Regression test: Resend's API sits behind Cloudflare, whose bot
    protection blocks urllib.request's default "Python-urllib/x.y" User-Agent
    outright with a generic 403 -- confirmed against a real deployment, where
    every real send failed until this header was added. Every other test in
    this file mocks urllib.request.urlopen entirely, so none of them could
    have caught a missing/wrong request header."""

    key_file = tmp_path / "resend_api_key"
    key_file.write_text("re_canary", encoding="utf-8")
    settings = Settings(email_provider="resend", resend_api_key_file=key_file)
    adapter = ResendAdapter(settings)
    response = MagicMock()
    response.__enter__.return_value = response
    response.__exit__.return_value = False
    response.read.return_value = json.dumps({"id": "resend-message-id"}).encode("utf-8")

    with patch("urllib.request.urlopen", return_value=response) as urlopen:
        asyncio.run(adapter.send(to="user@example.com", subject="Subject", body="Body"))

    sent_request = urlopen.call_args[0][0]
    user_agent = sent_request.get_header("User-agent")
    assert user_agent is not None
    assert "python-urllib" not in user_agent.lower()


def _refused(status: int, body: bytes) -> urllib.error.HTTPError:
    return urllib.error.HTTPError("https://api.resend.com", status, "", Message(), BytesIO(body))


@pytest.mark.parametrize(
    ("error", "said"),
    [
        (_refused(403, b'{"message": "The x.test domain is not verified"}'), "x.test domain is"),
        (_refused(401, b"<html>"), "HTTP 401"),
        # Raised as it is by urllib, not as a URLError.
        (http.client.RemoteDisconnected("closed without response"), "closed without response"),
        (http.client.IncompleteRead(b""), "IncompleteRead"),
    ],
)
def test_resend_adapter_says_why(tmp_path: Any, error: Exception, said: str) -> None:
    key_file = tmp_path / "resend_api_key"
    key_file.write_text("re_canary", encoding="utf-8")
    adapter = ResendAdapter(Settings(email_provider="resend", resend_api_key_file=key_file))

    with (
        patch("urllib.request.urlopen", side_effect=error),
        pytest.raises(EmailSendError) as raised,
    ):
        asyncio.run(adapter.send(to="user@example.com", subject="Subject", body="Body"))

    assert said in str(raised.value)
    assert "re_canary" not in str(raised.value)


def test_resend_adapter_wraps_transport_failures(tmp_path: Any) -> None:
    key_file = tmp_path / "resend_api_key"
    key_file.write_text("re_canary", encoding="utf-8")
    settings = Settings(email_provider="resend", resend_api_key_file=key_file)
    adapter = ResendAdapter(settings)

    with patch("urllib.request.urlopen", side_effect=urllib.error.URLError("down")):
        with pytest.raises(EmailSendError):
            asyncio.run(adapter.send(to="user@example.com", subject="Subject", body="Body"))


def test_resend_adapter_rejects_a_non_string_message_id(tmp_path: Any) -> None:
    key_file = tmp_path / "resend_api_key"
    key_file.write_text("re_canary", encoding="utf-8")
    settings = Settings(email_provider="resend", resend_api_key_file=key_file)
    adapter = ResendAdapter(settings)
    response = MagicMock()
    response.__enter__.return_value = response
    response.__exit__.return_value = False
    response.read.return_value = json.dumps({"id": 12345}).encode("utf-8")

    with patch("urllib.request.urlopen", return_value=response):
        with pytest.raises(EmailSendError):
            asyncio.run(adapter.send(to="user@example.com", subject="Subject", body="Body"))


def test_resend_adapter_rejects_an_unparseable_response(tmp_path: Any) -> None:
    key_file = tmp_path / "resend_api_key"
    key_file.write_text("re_canary", encoding="utf-8")
    settings = Settings(email_provider="resend", resend_api_key_file=key_file)
    adapter = ResendAdapter(settings)
    response = MagicMock()
    response.__enter__.return_value = response
    response.__exit__.return_value = False
    response.read.return_value = b"not-json"

    with patch("urllib.request.urlopen", return_value=response):
        with pytest.raises(EmailSendError):
            asyncio.run(adapter.send(to="user@example.com", subject="Subject", body="Body"))


def test_smtp_sends_html_as_an_alternative_to_the_text() -> None:
    fake_smtp = MagicMock()
    fake_smtp.__enter__.return_value = fake_smtp
    fake_smtp.__exit__.return_value = False

    with patch("smtplib.SMTP", return_value=fake_smtp):
        asyncio.run(
            SmtpAdapter(Settings()).send(
                to="u@example.com", subject="S", body="Plain", html="<p>Rich</p>"
            )
        )

    message = fake_smtp.send_message.call_args.args[0]
    assert message.get_content_type() == "multipart/alternative"
    parts = [part.get_content_type() for part in message.iter_parts()]
    assert parts == ["text/plain", "text/html"]
