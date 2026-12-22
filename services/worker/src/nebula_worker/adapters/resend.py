"""Stdlib-only Resend HTTP adapter (no SDK dependency for one JSON POST)."""

import asyncio
import http.client
import json
import urllib.error
import urllib.request

from nebula_worker import __version__
from nebula_worker.adapters.base import EmailSendError
from nebula_worker.settings import Settings

_RESEND_ENDPOINT = "https://api.resend.com/emails"
# Resend's API sits behind Cloudflare, whose bot protection blocks
# urllib.request's default "Python-urllib/x.y" User-Agent outright (a
# generic 403 "error code: 1010", no application-level detail) -- confirmed
# against a real deployment, isolated by reproducing the exact same request
# with and without this header. Any identifying, non-default value avoids it.
_USER_AGENT = f"nebula-worker/{__version__}"


def _refusal(error: urllib.error.HTTPError) -> str:
    """Resend's own words, such as an unverified sender domain, and the status."""

    try:
        said = " ".join(str(json.loads(error.read(2000))["message"]).split())
    except Exception:
        return f"HTTP {error.code}"
    return f"HTTP {error.code}, {said[:300]}"


class ResendAdapter:
    def __init__(self, settings: Settings) -> None:
        self._settings = settings

    async def send(self, *, to: str, subject: str, body: str, html: str | None = None) -> str:
        return await asyncio.to_thread(self._send_sync, to, subject, body, html)

    def _send_sync(self, to: str, subject: str, body: str, html: str | None = None) -> str:
        message: dict[str, object] = {
            "from": self._settings.email_from,
            "to": [to],
            "subject": subject,
            "text": body,
        }
        if html is not None:
            message["html"] = html
        payload = json.dumps(message).encode("utf-8")
        # The URL is the fixed https constant above, never user input -- ruff
        # can prove that for Request() itself, but not through the request
        # object handed to urlopen(), which still needs S310 suppressed.
        request = urllib.request.Request(
            _RESEND_ENDPOINT,
            data=payload,
            method="POST",
            headers={
                "Authorization": f"Bearer {self._settings.resend_api_key}",
                "Content-Type": "application/json",
                "User-Agent": _USER_AGENT,
            },
        )
        try:
            with urllib.request.urlopen(request, timeout=10) as response:  # noqa: S310
                body_bytes = response.read()
        except urllib.error.HTTPError as error:
            raise EmailSendError(f"Resend refused it: {_refusal(error)}") from error
        except (OSError, http.client.HTTPException) as error:
            raise EmailSendError(f"Resend did not answer: {error}") from error
        try:
            decoded = json.loads(body_bytes)
            message_id = decoded["id"]
        except (json.JSONDecodeError, KeyError, TypeError) as error:
            raise EmailSendError("Resend response was not understood") from error
        if not isinstance(message_id, str):
            raise EmailSendError("Resend response was not understood")
        return message_id
