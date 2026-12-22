"""Stdlib-only SMTP adapter (no new runtime dependency)."""

import asyncio
import smtplib
import ssl
import uuid
from email.message import EmailMessage

from nebula_worker.adapters.base import EmailSendError
from nebula_worker.settings import Settings


def _reason(error: Exception) -> str:
    """What the mail server said, without the recipient's address."""

    if isinstance(error, smtplib.SMTPRecipientsRefused):
        codes = sorted({code for code, _said in error.recipients.values()})
        return f"the server refused the recipient ({', '.join(map(str, codes))})"
    if isinstance(error, smtplib.SMTPResponseException):
        said = error.smtp_error
        words = said.decode("utf-8", "replace") if isinstance(said, bytes) else str(said)
        return f"{error.smtp_code} {' '.join(words.split())[:300]}"
    return str(error) or type(error).__name__


class SmtpAdapter:
    def __init__(self, settings: Settings) -> None:
        self._settings = settings

    async def send(self, *, to: str, subject: str, body: str, html: str | None = None) -> str:
        try:
            return await asyncio.to_thread(self._send_sync, to, subject, body, html)
        except (OSError, smtplib.SMTPException) as error:
            raise EmailSendError(f"SMTP delivery failed: {_reason(error)}") from error

    def _send_sync(self, to: str, subject: str, body: str, html: str | None = None) -> str:
        message = EmailMessage()
        message["Subject"] = subject
        message["From"] = self._settings.email_from
        message["To"] = to
        message_id = f"<{uuid.uuid4()}@nebula-worker>"
        message["Message-ID"] = message_id
        message.set_content(body)
        if html is not None:
            # multipart/alternative: the plain text stays the fallback part.
            message.add_alternative(html, subtype="html")

        settings = self._settings
        connection: smtplib.SMTP
        if settings.smtp_implicit_tls:
            connection = smtplib.SMTP_SSL(
                settings.smtp_host, settings.smtp_port, timeout=10, context=self._tls()
            )
        else:
            connection = smtplib.SMTP(settings.smtp_host, settings.smtp_port, timeout=10)
        with connection as smtp:
            if settings.smtp_starttls and not settings.smtp_implicit_tls:
                # Verified: smtplib's default context checks no certificate,
                # and a reset link is an account (audit AUD-001).
                smtp.starttls(context=self._tls())
            password = self._settings.smtp_password
            if self._settings.smtp_username and password:
                smtp.login(self._settings.smtp_username, password)
            smtp.send_message(message)
        return message_id

    def _tls(self) -> ssl.SSLContext:
        ca = self._settings.smtp_ca_file
        return ssl.create_default_context(cafile=str(ca) if ca else None)
