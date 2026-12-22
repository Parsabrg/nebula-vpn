"""Real-PostgreSQL proof of when an erased account's rows go.

The rule is about foreign keys and about what a server may still hold, and a
scripted session shows neither.
"""

import asyncio
import os
from datetime import UTC, datetime
from typing import cast
from uuid import uuid4

import pytest
from sqlalchemy import text
from test_access_expiry_integration import _KEYS
from test_provisioning_concurrency import AlwaysAllowingRedis, _fake_agent_builder, _key_material

from nebula_api.account_erasure import erase_account, remove_erased_accounts
from nebula_api.auth.redis_state import RedisAuthState
from nebula_api.db.engine import create_database_engine, create_session_factory
from nebula_api.models.identity import User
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
def test_an_erased_account_goes_only_once_its_keys_are_off_the_server() -> None:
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
    code = f"erased-{unique}"
    names = ("confirmed", "waiting", "failed", "kept")
    keys = dict(zip(names, _KEYS.values(), strict=False))
    users = {name: uuid4() for name in names}
    devices = {name: uuid4() for name in names}

    async def execute(sql: str, **params: object) -> None:
        async with engine.begin() as connection:
            await connection.execute(text(sql), params)

    async def value(sql: str, **params: object) -> object:
        async with engine.begin() as connection:
            return await connection.scalar(text(sql), params)

    async def there(name: str) -> bool:
        return bool(await value("SELECT 1 FROM users WHERE id = :id", id=users[name]))

    async def peer_state(name: str) -> object:
        return await value(
            "SELECT state FROM wireguard_peers WHERE device_id = :id", id=devices[name]
        )

    async def set_peer(name: str, state: str) -> None:
        for table in ("wireguard_peers", "device_protocol_credentials"):
            await execute(
                f"UPDATE {table} SET state = :state, "  # noqa: S608
                "revoked_at = CASE WHEN :gone THEN now() END WHERE device_id = :id",
                state=state,
                gone=state == "revoked",
                id=devices[name],
            )

    async def scenario() -> None:
        await seed_wireguard_protocol(session_factory)
        await create_vpn_server(
            session_factory,
            code=code,
            display_name="Erased Test VPS",
            agent_host=f"{code}.internal",
            agent_port=9443,
            public_host=f"{code}.internal",
            wireguard_client_pool="192.0.2.0/24",
            wireguard_gateway_address="192.0.2.1",
            maximum_devices=1000,
            state="active",
        )
        for name in names:
            email = f"{name}-{unique}@example.com"
            await execute(
                "INSERT INTO users (id, email, email_normalized, password_hash, state, "
                "device_limit, activated_at) VALUES "
                "(:id, :email, :email, 'erased-test-hash', 'active', 3, now())",
                id=users[name],
                email=email,
            )
            await execute(
                "INSERT INTO devices (id, user_id, name, platform, client_version) "
                "VALUES (:id, :user_id, 'erased-test-device', 'android', '1.0.0')",
                id=devices[name],
                user_id=users[name],
            )
            await grant_user_server_access(session_factory, user_email=email, server_code=code)
            await provisioning.request_peer(
                user_id=users[name],
                device_id=devices[name],
                server_code=code,
                protocol_profile_code=WIREGUARD_PROFILE_CODE,
                public_key=keys[name],
                network_prefix="192.0.2.0/24",
                request_id=uuid4(),
            )
        await set_peer("failed", "failed")
        for name in ("confirmed", "waiting", "failed"):
            async with session_factory() as session:
                user = await session.get(User, users[name])
                assert user is not None
                await erase_account(session, user, now=datetime.now(UTC))
                await session.commit()
        await set_peer("confirmed", "revoked")
        # Not erased, whatever its keys say.
        await set_peer("kept", "revoked")
        digest = uuid4().hex
        await execute(
            "INSERT INTO credential_usage (id, protocol, identity, rx_bytes, tx_bytes) "
            "VALUES (:id, 'wireguard', :digest, 5, 7)",
            id=uuid4(),
            digest=digest,
        )
        totals = "SELECT sum(rx_bytes + tx_bytes) FROM credential_usage"
        before = await value(totals)

        assert await remove_erased_accounts(session_factory, now=datetime.now(UTC)) >= 1

        assert not await there("confirmed")
        assert await peer_state("confirmed") is None
        assert await value("SELECT 1 FROM devices WHERE id = :id", id=devices["confirmed"]) is None
        # A server may still hold these two: the rows stay to track them.
        assert await there("waiting")
        assert await peer_state("waiting") == "revoking"
        assert await there("failed")
        assert await peer_state("failed") == "revoking"
        assert await there("kept")
        assert await value(totals) == before

        # The server confirms both, and they go as well.
        await set_peer("waiting", "revoked")
        await set_peer("failed", "revoked")
        assert await remove_erased_accounts(session_factory, now=datetime.now(UTC)) == 2
        assert not await there("waiting")
        assert not await there("failed")
        assert await there("kept")

    async def main() -> None:
        try:
            await scenario()
        finally:
            await engine.dispose()

    asyncio.run(main())
