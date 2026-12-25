"""Real-PostgreSQL proof that a signed-out device gives up its place when needed."""

import asyncio
import os
from datetime import UTC, datetime, timedelta
from typing import cast
from uuid import UUID, uuid4

import pytest
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from sqlalchemy import select, text

from nebula_api.auth.key_material import AuthKeyMaterial
from nebula_api.auth.redis_state import RedisAuthState
from nebula_api.auth.user_service import UserAuthService
from nebula_api.db.engine import create_database_engine, create_session_factory
from nebula_api.models.identity import User
from nebula_api.settings import Settings


@pytest.mark.skipif(
    not os.environ.get("NEBULA_DATABASE_URL"), reason="PostgreSQL is not configured"
)
@pytest.mark.parametrize(
    ("sessions", "limit", "fits", "given_up"),
    [
        # Each session: days since it was last used; None is signed out.
        ([1, 1], 3, True, 0),
        ([1, 1, 1], 3, False, 0),
        ([1, None, None], 3, True, 1),
        ([None, None, None], 1, True, 3),
        # Not enough places to gain: nothing is taken away for nothing.
        ([1, 1, None], 2, False, 0),
    ],
)
def test_only_signed_out_devices_make_room(
    sessions: list[int | None], limit: int, fits: bool, given_up: int
) -> None:
    engine = create_database_engine(os.environ["NEBULA_DATABASE_URL"])
    factory = create_session_factory(engine)
    private = Ed25519PrivateKey.generate()
    service = UserAuthService(
        factory,
        cast(RedisAuthState, object()),
        AuthKeyMaterial(
            private, {"v1": private.public_key()}, {1: b"p" * 32}, {1: b"m" * 32}, {1: b"x" * 32}
        ),
        Settings(env="test"),
    )
    user_id = uuid4()
    now = datetime.now(UTC)
    devices: list[UUID] = [uuid4() for _ in sessions]
    link = uuid4()

    async def scenario() -> tuple[bool, set[UUID]]:
        try:
            async with factory() as session:
                await session.execute(
                    text(
                        """insert into users (id, email, email_normalized, username,
                                              username_normalized, password_hash, state,
                                              device_limit, dns_profile,
                                              traffic_baseline_bytes, activated_at)
                           values (:id, :email, :email, :name, :name, 'places-test-hash',
                                   'active', :limit, 'default', 0, :now)"""
                    ),
                    {
                        "id": user_id,
                        "email": f"places-{user_id.hex[:10]}@example.test",
                        "name": f"places{user_id.hex[:9]}",
                        "limit": limit + 1,  # One more, for the link below.
                        "now": now,
                    },
                )
                # The link for other apps has no session, and must stay.
                for device, platform in [(d, "android") for d in devices] + [(link, "ios")]:
                    await session.execute(
                        text(
                            """insert into devices (id, user_id, name, platform,
                                                    client_version, state)
                               values (:id, :user, 'Phone', :platform, '1', 'active')"""
                        ),
                        {"id": device, "user": user_id, "platform": platform},
                    )
                for index, (device, used) in enumerate(zip(devices, sessions, strict=True)):
                    await session.execute(
                        text(
                            """insert into user_sessions (id, user_id, device_id, family_id,
                                                          state, created_at, expires_at,
                                                          last_seen_at, revoked_at)
                               values (:id, :user, :device, :family, :state, :created,
                                       :expires, :seen, :revoked)"""
                        ),
                        {
                            "id": uuid4(),
                            "user": user_id,
                            "device": device,
                            "family": uuid4(),
                            "state": "revoked" if used is None else "active",
                            "created": now - timedelta(days=60),
                            "expires": now + timedelta(days=1),
                            # The later in the list, the longer unused.
                            "seen": now - timedelta(days=(used or 10) + index),
                            "revoked": now if used is None else None,
                        },
                    )
                user = await session.scalar(select(User).where(User.id == user_id))
                assert user is not None
                room = await service._make_room(session, user=user, now=now, request_id=uuid4())
                gone = await session.scalars(
                    text("select id from devices where user_id = :id and state = 'revoked'"),
                    {"id": user_id},
                )
                return room, set(gone.all())  # Never committed: nothing to clean up.
        finally:
            await engine.dispose()

    room, gone = asyncio.run(scenario())

    assert room is fits
    assert gone == set(devices[len(devices) - given_up :] if given_up else [])
