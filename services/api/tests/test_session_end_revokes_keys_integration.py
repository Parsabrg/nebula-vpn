"""Real-PostgreSQL proof that a signed-out device loses its VPN keys.

Ending a session used to leave them live: after a password change, a lost
laptop was signed out and still had a working tunnel.
"""

import asyncio
import os
from datetime import UTC, datetime, timedelta
from typing import cast
from uuid import UUID, uuid4

import pytest
from sqlalchemy import text
from test_access_expiry_integration import _KEYS
from test_provisioning_concurrency import AlwaysAllowingRedis, _fake_agent_builder, _key_material

from nebula_api.auth.redis_state import RedisAuthState
from nebula_api.auth.session_revocation import (
    end_access_for_new_password,
    revoke_all_user_sessions,
    revoke_session,
)
from nebula_api.db.engine import create_database_engine, create_session_factory
from nebula_api.models.identity import Device, UserSession
from nebula_api.models.types import LifecycleState
from nebula_api.provisioning.service import ProvisioningService
from nebula_api.settings import Settings
from nebula_api.topology_seed import (
    WIREGUARD_PROFILE_CODE,
    create_vpn_server,
    grant_user_server_access,
    seed_wireguard_protocol,
)


@pytest.mark.skipif(
    not os.environ.get("NEBULA_DATABASE_URL"), reason="PostgreSQL is not configured"
)
def test_ending_a_session_takes_the_devices_keys_and_no_others() -> None:
    engine = create_database_engine(os.environ["NEBULA_DATABASE_URL"])
    session_factory = create_session_factory(engine)
    provisioning = ProvisioningService(
        session_factory,
        cast(RedisAuthState, AlwaysAllowingRedis()),
        Settings(env="test"),
        _fake_agent_builder(),
        _key_material(),
    )
    unique = uuid4().hex[:12]
    code = f"signout-{unique}"
    user_id = uuid4()
    # Changing the password from "current"; "stale" ran out of session long
    # ago; "link" is a subscription's device, which never signs in.
    names = ("current", "other", "stale", "link")
    keys = dict(zip(names, _KEYS.values(), strict=False))
    devices = {name: uuid4() for name in names}

    async def execute(sql: str, **params: object) -> None:
        async with engine.begin() as connection:
            await connection.execute(text(sql), params)

    async def live() -> set[str]:
        async with engine.begin() as connection:
            rows = await connection.execute(
                text(
                    "SELECT device_id FROM wireguard_peers "
                    "WHERE state IN ('requested', 'applying', 'active')"
                )
            )
        held = {row.device_id for row in rows}
        return {name for name in names if devices[name] in held}

    async def give_key(name: str) -> None:
        await provisioning.request_peer(
            user_id=user_id,
            device_id=devices[name],
            server_code=code,
            protocol_profile_code=WIREGUARD_PROFILE_CODE,
            public_key=keys[name],
            network_prefix="192.0.2.0/24",
            request_id=uuid4(),
        )

    async def sign_in(name: str, *, state: LifecycleState = LifecycleState.ACTIVE) -> UUID:
        now = datetime.now(UTC)
        session_id = uuid4()
        async with session_factory() as session:
            session.add(
                UserSession(
                    id=session_id,
                    user_id=user_id,
                    device_id=devices[name],
                    family_id=uuid4(),
                    state=state,
                    revoked_at=now if state is LifecycleState.REVOKED else None,
                    expires_at=now + timedelta(days=30),
                    last_seen_at=now,
                )
            )
            await session.commit()
        return session_id

    async def end(session_id: UUID) -> None:
        async with session_factory() as session:
            row = await session.get(UserSession, session_id)
            assert row is not None
            await revoke_session(session, row, now=datetime.now(UTC))
            await session.commit()

    async def scenario() -> None:
        await seed_wireguard_protocol(session_factory)
        await create_vpn_server(
            session_factory,
            code=code,
            display_name="Sign-out Test VPS",
            agent_host=f"{code}.internal",
            agent_port=9443,
            public_host=f"{code}.internal",
            wireguard_client_pool="192.0.2.0/24",
            wireguard_gateway_address="192.0.2.1",
            maximum_devices=1000,
            state="active",
        )
        email = f"signout-{unique}@example.com"
        await execute(
            "INSERT INTO users (id, email, email_normalized, password_hash, state, "
            "device_limit, activated_at) VALUES "
            "(:id, :email, :email, 'signout-test-hash', 'active', 9, now())",
            id=user_id,
            email=email,
        )
        await grant_user_server_access(session_factory, user_email=email, server_code=code)
        for name in names:
            await execute(
                "INSERT INTO devices (id, user_id, name, platform, client_version) "
                "VALUES (:id, :user_id, 'signout-test-device', :platform, '1.0.0')",
                platform="ios" if name == "link" else "android",
                id=devices[name],
                user_id=user_id,
            )
            await give_key(name)
        await sign_in("current")
        earlier = await sign_in("other", state=LifecycleState.REVOKED)
        latest = await sign_in("other")
        await sign_in("stale", state=LifecycleState.REVOKED)
        assert await live() == set(names)

        # An old session's token turning up again must not cut a device that
        # has signed in since.
        await end(earlier)
        assert await live() == set(names)

        await end(latest)
        assert await live() == {"current", "stale", "link"}

        async def link_state() -> str:
            async with session_factory() as session:
                device = await session.get(Device, devices["link"])
                assert device is not None
                return device.state.value

        # Signing everyone out alone (an account being disabled) leaves the link.
        async with session_factory() as session:
            await revoke_all_user_sessions(
                session, user_id, now=datetime.now(UTC), keep_device_id=devices["current"]
            )
            await session.commit()
        assert await live() == {"current", "link"}
        assert await link_state() == "active"

        # A password change: this device stays connected, the link ends too.
        async with session_factory() as session:
            await end_access_for_new_password(
                session, user_id, now=datetime.now(UTC), keep_device_id=devices["current"]
            )
            await session.commit()
        assert await live() == {"current"}
        assert await link_state() == "revoked"

        # A reset by e-mail: nobody stays.
        async with session_factory() as session:
            await end_access_for_new_password(session, user_id, now=datetime.now(UTC))
            await session.commit()
        assert await live() == set()

    async def run() -> None:
        try:
            await scenario()
        finally:
            await engine.dispose()

    asyncio.run(run())
