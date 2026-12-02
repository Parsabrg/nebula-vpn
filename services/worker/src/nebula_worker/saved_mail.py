"""Email settings saved in the admin panel (nebula_api/mail_settings.py).

When a row is saved it replaces the installer's NEBULA_EMAIL_* for sending;
read before each batch, so a change applies within one poll. The saved
password or Resend key is AES-256-GCM under the settings key file the API
wrote it with; keep the format in sync with the API's encrypt_secret.
"""

import base64
import logging
import re

from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from pydantic import SecretStr
from sqlalchemy import text
from sqlalchemy.ext.asyncio import AsyncEngine

from nebula_worker.settings import Settings

_LOGGER = logging.getLogger(__name__)
SECRET_PURPOSE = b"nebula:mail-secret:v1"
_SECRET = re.compile(r"^v1:([0-9]{1,10}):([A-Za-z0-9_-]+)$")
_ROW_SQL = text(
    "SELECT provider, email_from, smtp_host, smtp_port, smtp_username, smtp_security, secret "
    "FROM mail_settings LIMIT 1"
)


class SavedMailError(RuntimeError):
    """A saved row the worker cannot use: no key file, or one that does not open it."""


def decrypt_secret(key: bytes, value: str) -> str:
    match = _SECRET.match(value)
    if match is None:
        raise SavedMailError("the saved secret is not in a known form")
    raw = base64.urlsafe_b64decode(match[2] + "=" * (-len(match[2]) % 4))
    try:
        return AESGCM(key).decrypt(raw[:12], raw[12:], SECRET_PURPOSE).decode()
    except Exception as error:
        raise SavedMailError("the settings key does not open the saved secret") from error


def apply(settings: Settings, row: tuple[object, ...] | None) -> Settings:
    """[settings] with a saved row laid over it; unchanged without one."""

    if row is None:
        return settings
    provider, email_from, host, port, username, security, secret = row
    plain = ""
    if secret:
        if settings.settings_encryption_key_file is None:
            raise SavedMailError("no settings key file to open the saved secret")
        plain = decrypt_secret(settings.settings_encryption_key_file.read_bytes(), str(secret))
    update: dict[str, object] = {"email_provider": provider, "email_from": email_from}
    if provider == "smtp":
        update |= {
            "smtp_host": host,
            "smtp_port": port,
            "smtp_username": username,
            "smtp_starttls": security == "starttls",
            "smtp_implicit_tls": security == "tls",
            "smtp_password_value": SecretStr(plain),
        }
    else:
        update["resend_api_key_value"] = SecretStr(plain)
    return settings.model_copy(update=update)


async def effective(engine: AsyncEngine, settings: Settings) -> Settings:
    """What to send with now. A saved row that cannot be used is logged and
    the installer's settings are used instead, so mail does not stop."""

    try:
        async with engine.connect() as connection:
            row = (await connection.execute(_ROW_SQL)).first()
        return apply(settings, tuple(row) if row is not None else None)
    except SavedMailError:
        _LOGGER.error("email settings saved in the panel cannot be used", exc_info=True)
    except Exception:
        _LOGGER.warning("could not read the email settings saved in the panel", exc_info=True)
    return settings
