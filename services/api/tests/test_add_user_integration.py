"""Real-PostgreSQL proof that an account an administrator adds is a whole one:
it can be activated, its code can be sent again, and it cannot be made twice."""

import asyncio
import json
import os
from typing import cast
from uuid import uuid4

import pytest
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from sqlalchemy import text

from nebula_api.accounts.email_outbox import EmailOutboxRedisClient
from nebula_api.accounts.service import (
    AccountRequestConflict,
    AccountRequestService,
    AddedUser,
)
from nebula_api.auth.key_material import AuthKeyMaterial
from nebula_api.auth.redis_state import RateBucket, RedisAuthState
from nebula_api.db.engine import create_database_engine, create_session_factory
from nebula_api.settings import Settings


class AlwaysAllowingRedis:
    async def rate_limit(
        self, buckets: tuple[RateBucket, ...], *, limit: int, window_seconds: int
    ) -> bool:
        del buckets, limit, window_seconds
        return True


class Outbox:
    def __init__(self) -> None:
        self.sent: list[dict[str, str]] = []

    async def set(self, name: str, value: str, *, ex: int, nx: bool) -> object:
        del name, ex, nx
        self.sent.append(json.loads(value))
        return True


@pytest.mark.skipif(
    not os.environ.get("NEBULA_DATABASE_URL"), reason="PostgreSQL is not configured"
)
def test_an_added_user_can_activate_and_is_added_once() -> None:
    engine = create_database_engine(os.environ["NEBULA_DATABASE_URL"])
    private = Ed25519PrivateKey.generate()
    outbox = Outbox()
    service = AccountRequestService(
        create_session_factory(engine),
        cast(RedisAuthState, AlwaysAllowingRedis()),
        cast(EmailOutboxRedisClient, outbox),
        AuthKeyMaterial(
            private, {"v1": private.public_key()}, {1: b"p" * 32}, {1: b"m" * 32}, {1: b"x" * 32}
        ),
        Settings(env="test"),
    )
    admin_id = uuid4()
    unique = uuid4().hex[:10]

    async def add(email: str, *, username: str | None = None, send: bool = False) -> AddedUser:
        return await service.add_user(
            email=email,
            username=username,
            admin_id=admin_id,
            network_prefix="203.0.113.0/24",
            request_id=uuid4(),
            with_access=True,
            send=send,
        )

    async def value(statement: str, **parameters: object) -> object:
        async with engine.begin() as connection:
            return await connection.scalar(text(statement), parameters)

    async def scenario() -> None:
        await_admin = (
            "INSERT INTO admin_users (id, email, email_normalized, password_hash, role, state) "
            "VALUES (:id, :email, :email, 'hash', 'owner', 'active') RETURNING 1"
        )
        await value(await_admin, id=admin_id, email=f"admin-{unique}@example.com")
        try:
            # By code: nothing is emailed, and the code opens the account.
            by_code = await add(f" By-Code-{unique}@example.com ", username=f"Code{unique}")
            assert by_code.code is not None
            assert outbox.sent == []
            deliveries = "SELECT count(*) FROM email_deliveries WHERE subject_id = :id"
            assert await value(deliveries, id=by_code.user_id) == 0
            await service.confirm_activation(
                raw_token=by_code.code,
                new_password=f"chosen-by-the-person-{unique}",
                network_prefix="203.0.113.0/24",
                request_id=uuid4(),
            )
            state = "SELECT state FROM users WHERE id = :id"
            assert await value(state, id=by_code.user_id) == "active"

            # By email: the code is in the mail, and only there.
            by_mail_address = f"by-mail-{unique}@example.com"
            by_mail = await add(by_mail_address, send=True)
            assert by_mail.code is None
            assert [mail["email"] for mail in outbox.sent] == [by_mail_address]
            assert await value(deliveries, id=by_mail.user_id) == 1
            # Its request stands behind it, so a new code can be made later.
            code, _ = await service.show_activation(email=by_mail_address, admin_id=admin_id)
            assert code

            # Taken: the email in another case, the username, and twice at once.
            with pytest.raises(AccountRequestConflict, match="this email already exists"):
                await add(f"BY-CODE-{unique}@example.com")
            with pytest.raises(AccountRequestConflict, match="this username already exists"):
                await add(f"other-{unique}@example.com", username=f"code{unique}")
            twice = await asyncio.gather(
                *(add(f"twice-{unique}@example.com") for _ in range(2)), return_exceptions=True
            )
            assert sorted(type(one).__name__ for one in twice) == [
                "AccountRequestConflict",
                "AddedUser",
            ]

            # Someone who asked and is waiting is not given a second request.
            waiting = f"waiting-{unique}@example.com"
            await service.submit_request(
                email=waiting, username=None, network_prefix="203.0.113.0/24", request_id=uuid4()
            )
            with pytest.raises(AccountRequestConflict, match="waiting under Requests"):
                await add(waiting)
            users = "SELECT count(*) FROM users WHERE email_normalized = :email"
            assert await value(users, email=waiting) == 0
        finally:
            await engine.dispose()

    asyncio.run(scenario())
