"""Send one email through the configured provider, now, and say how it went.

`python -m nebula_worker.send_test <address>`: the installer runs it so a
wrong API key, sender or SMTP password shows at install time rather than at
the first person's sign-up, when it reads as Nebula never sending anything.
"""

import asyncio
import sys

from nebula_worker.adapters.base import EmailAdapter, EmailSendError
from nebula_worker.db import create_worker_engine
from nebula_worker.main import build_adapter
from nebula_worker.saved_mail import effective
from nebula_worker.settings import Settings, get_settings

SUBJECT = "Nebula: email works"
BODY = (
    "This is the test message from your Nebula server's installer.\n\n"
    "Sign-up confirmations and password resets will arrive the same way.\n"
)


async def send_test(adapter: EmailAdapter, to: str) -> str:
    return await adapter.send(to=to, subject=SUBJECT, body=BODY)


async def current_settings() -> Settings:
    """What the worker sends with now: the panel's settings once saved there."""

    settings = get_settings()
    engine = create_worker_engine(settings.database_url.get_secret_value())
    try:
        return await effective(engine, settings)
    finally:
        await engine.dispose()


async def run(to: str) -> None:
    await send_test(build_adapter(await current_settings()), to)


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    if len(args) != 1 or "@" not in args[0]:
        print("usage: python -m nebula_worker.send_test <address>", file=sys.stderr)
        return 2
    try:
        asyncio.run(run(args[0]))
    except (EmailSendError, OSError, ValueError) as error:  # the last two: no key file
        print(f"not sent: {error}", file=sys.stderr)
        return 1
    print(f"sent to {args[0]}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
