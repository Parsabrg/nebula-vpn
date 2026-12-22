"""Real-PostgreSQL proof that a refresh cannot deadlock with an account change.

A sign-in, a password change and an admin's change lock the account and then
its sessions. A refresh or sign-out that held a session while it waited for
the account met them the other way round, and PostgreSQL failed one of them.
So did an admin ending one session or device, which took the session and then
its token while a refresh held the token.
"""

import asyncio
import os
from datetime import UTC, datetime, timedelta
from typing import cast
from uuid import uuid4

import pytest
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from sqlalchemy import text

from nebula_api.auth.key_material import AuthKeyMaterial
from nebula_api.auth.opaque_tokens import digest_opaque_token, issue_opaque_token
from nebula_api.auth.redis_state import RedisAuthState
from nebula_api.auth.user_service import UserAuthService
from nebula_api.db.engine import create_database_engine, create_session_factory
from nebula_api.settings import Settings
from nebula_api.user_management.service import UserManagementService

_PEPPERS = {1: b"p" * 32}


class _AllowingRedis:
    async def rate_limit(self, *_args: object, **_kwargs: object) -> bool:
        return True


@pytest.mark.skipif(
    not os.environ.get("NEBULA_DATABASE_URL"), reason="PostgreSQL is not configured"
)
@pytest.mark.parametrize("action", ["refresh", "logout", "revoke_session", "revoke_device"])
def test_the_account_is_locked_before_its_session(action: str) -> None:
    engine = create_database_engine(os.environ["NEBULA_DATABASE_URL"])
    private = Ed25519PrivateKey.generate()
    service = UserAuthService(
        create_session_factory(engine),
        cast(RedisAuthState, _AllowingRedis()),
        AuthKeyMaterial(
            private, {"v1": private.public_key()}, _PEPPERS, {1: b"m" * 32}, {1: b"x" * 32}
        ),
        Settings(env="test"),
    )
    admins = UserManagementService(
        create_session_factory(engine),
        cast(RedisAuthState, _AllowingRedis()),
        Settings(env="test"),
    )
    user_id, device_id, session_id = uuid4(), uuid4(), uuid4()
    now = datetime.now(UTC)
    token = issue_opaque_token(1)
    digest = digest_opaque_token(token, _PEPPERS, namespace="refresh")

    async def scenario() -> None:
        async with engine.begin() as connection:
            await connection.execute(
                text(
                    """insert into users (id, email, email_normalized, username,
                                          username_normalized, password_hash, state,
                                          device_limit, dns_profile, traffic_baseline_bytes,
                                          activated_at)
                       values (:id, :email, :email, :name, :name, 'lock-order-test-hash',
                               'active', 3, 'default', 0, :now)"""
                ),
                {
                    "id": user_id,
                    "email": f"locks-{user_id.hex[:10]}@example.test",
                    "name": f"locks{user_id.hex[:10]}",
                    "now": now,
                },
            )
            await connection.execute(
                text(
                    """insert into devices (id, user_id, name, platform, client_version, state)
                       values (:id, :user, 'Phone', 'android', '0.1.43', 'active')"""
                ),
                {"id": device_id, "user": user_id},
            )
            await connection.execute(
                text(
                    """insert into user_sessions (id, user_id, device_id, family_id, state,
                                                  expires_at, last_seen_at)
                       values (:id, :user, :device, :family, 'active', :expires, :now)"""
                ),
                {
                    "id": session_id,
                    "user": user_id,
                    "device": device_id,
                    "family": uuid4(),
                    "expires": now + timedelta(days=30),
                    "now": now,
                },
            )
            await connection.execute(
                text(
                    """insert into refresh_tokens (id, session_id, token_digest, key_version,
                                                   state, expires_at)
                       values (:id, :session, :digest, 1, 'active', :expires)"""
                ),
                {
                    "id": uuid4(),
                    "session": session_id,
                    "digest": digest.value,
                    "expires": now + timedelta(days=30),
                },
            )

        arguments: dict[str, object] = {"request_id": uuid4()}
        if action.startswith("revoke"):
            call = getattr(admins, action)
            arguments |= {"user_id": user_id, "admin_id": uuid4()}
            arguments |= (
                {"session_id": session_id}
                if action == "revoke_session"
                else {"device_id": device_id}
            )
        else:
            call = getattr(service, action)
            arguments["refresh_token"] = token
        if action != "logout":
            arguments["network_prefix"] = "203.0.113.0/24"
        try:
            async with engine.begin() as connection:
                # What a password change holds while it checks the password.
                await connection.execute(
                    text("select id from users where id = :id for update"), {"id": user_id}
                )
                waiting = asyncio.create_task(call(**arguments))
                await asyncio.sleep(1)
                assert not waiting.done()
                # And what it takes next: free, or the two would deadlock.
                await connection.execute(
                    text("select id from user_sessions where id = :id for update nowait"),
                    {"id": session_id},
                )
                await connection.execute(
                    text("select id from refresh_tokens where session_id = :id for update nowait"),
                    {"id": session_id},
                )
            await asyncio.wait_for(waiting, 10)
        finally:
            await engine.dispose()

    asyncio.run(scenario())
