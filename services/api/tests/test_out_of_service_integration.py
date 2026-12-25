"""Real-PostgreSQL proof that a server out of service keeps no keys."""

import asyncio
import os
from typing import cast
from uuid import UUID, uuid4

import pytest
from sqlalchemy import text
from test_access_expiry_integration import _KEYS
from test_provisioning_concurrency import AlwaysAllowingRedis, _fake_agent_builder, _key_material

from nebula_api.agent_client.client import AgentClient, AgentUnreachable
from nebula_api.auth.redis_state import RedisAuthState
from nebula_api.db.engine import create_database_engine, create_session_factory
from nebula_api.models.types import ServerState
from nebula_api.provisioning.reconciliation import run_reconciliation
from nebula_api.provisioning.revocation import credentials_awaiting_removal
from nebula_api.provisioning.service import ProvisioningService
from nebula_api.settings import Settings
from nebula_api.topology_admin.service import TopologyAdminService
from nebula_api.topology_seed import (
    WIREGUARD_PROFILE_CODE,
    create_vpn_server,
    grant_user_server_access,
    seed_wireguard_protocol,
)


class _DeadServer:
    """An agent that never answers, and the servers it was asked on."""

    def __init__(self) -> None:
        self.asked: list[str] = []

    def __call__(self, host: str, _port: int) -> AgentClient:
        self.host = host
        return cast(AgentClient, self)

    async def __aenter__(self) -> "_DeadServer":
        return self

    async def __aexit__(self, *_args: object) -> None:
        return None

    async def reconcile(self, _request: object) -> object:
        self.asked.append(self.host)
        raise AgentUnreachable("no answer")


@pytest.mark.skipif(
    not os.environ.get("NEBULA_DATABASE_URL"), reason="PostgreSQL is not configured"
)
def test_a_server_out_of_service_loses_its_keys_and_gets_new_ones_back() -> None:
    engine = create_database_engine(os.environ["NEBULA_DATABASE_URL"])
    factory = create_session_factory(engine)
    settings = Settings(env="test")
    provisioning = ProvisioningService(
        factory,
        cast(RedisAuthState, AlwaysAllowingRedis()),
        settings,
        _fake_agent_builder(),
        _key_material(),
    )
    unique = uuid4().hex[:12]
    codes = [f"out-{unique}", f"stays-{unique}"]
    user_id, device_id = uuid4(), uuid4()
    email = f"out-{unique}@example.com"
    key = next(iter(_KEYS.values()))

    async def execute(sql: str, **params: object) -> None:
        async with engine.begin() as connection:
            await connection.execute(text(sql), params)

    async def states() -> list[str]:
        async with engine.begin() as connection:
            rows = await connection.execute(
                text(
                    "SELECT s.code, p.state FROM wireguard_peers p "
                    "JOIN vpn_servers s ON s.id = p.vpn_server_id WHERE p.device_id = :id "
                    "AND p.state <> 'revoked'"
                ),
                {"id": device_id},
            )
            found = {code: state for code, state in rows}
        return [found.get(code, "none") for code in codes]

    async def connect(code: str) -> None:
        await provisioning.request_peer(
            user_id=user_id,
            device_id=device_id,
            server_code=code,
            protocol_profile_code=WIREGUARD_PROFILE_CODE,
            public_key=key,
            network_prefix="192.0.2.0/24",
            request_id=uuid4(),
        )

    async def server_id(code: str) -> UUID:
        async with engine.begin() as connection:
            return cast(
                UUID,
                await connection.scalar(
                    text("SELECT id FROM vpn_servers WHERE code = :c"), {"c": code}
                ),
            )

    async def scenario() -> None:
        await seed_wireguard_protocol(factory)
        await execute(
            "INSERT INTO users (id, email, email_normalized, password_hash, state, "
            "device_limit, activated_at) VALUES (:id, :email, :email, 'out-test-hash', "
            "'active', 3, now())",
            id=user_id,
            email=email,
        )
        await execute(
            "INSERT INTO devices (id, user_id, name, platform, client_version) "
            "VALUES (:id, :user, 'out-test-device', 'android', '1.0.0')",
            id=device_id,
            user=user_id,
        )
        for number, code in enumerate(codes):
            await create_vpn_server(
                factory,
                code=code,
                display_name=code,
                agent_host=f"{code}.internal",
                agent_port=9443,
                public_host=f"{code}.internal",
                wireguard_client_pool=f"198.51.{100 + number}.0/24",
                wireguard_gateway_address=f"198.51.{100 + number}.1",
                maximum_devices=10,
                state="active",
            )
            await grant_user_server_access(factory, user_email=email, server_code=code)
            await connect(code)
        assert await states() == ["active", "active"]

        topology = TopologyAdminService(factory)
        change = {"server_id": await server_id(codes[0]), "admin_id": uuid4()}
        await topology.set_vpn_server_state(
            **change, state=ServerState.MAINTENANCE, request_id=uuid4()
        )
        assert await states() == ["active", "active"]
        await topology.set_vpn_server_state(
            **change, state=ServerState.DISABLED, request_id=uuid4()
        )
        assert await states() == ["revoking", "active"]
        assert await credentials_awaiting_removal(factory)

        # Gone for good, say: asked, but no problem to mail anybody about.
        await execute(
            "UPDATE wireguard_peers SET state = 'revoked', revoked_at = now() "
            "WHERE device_id <> :id AND state <> 'revoked'",
            id=device_id,
        )
        await execute(
            "UPDATE vpn_servers SET state = 'maintenance' WHERE code = :code", code=codes[1]
        )
        dead = _DeadServer()
        summary = await run_reconciliation(factory, dead, settings, _key_material())
        assert f"{codes[0]}.internal" in dead.asked
        assert summary.ambiguous == dead.asked.count(f"{codes[1]}.internal") == 1
        assert await states() == ["revoking", "active"]
        # Nor does it hold back a removal on a server in use, however small
        # the batch.
        await execute(
            "UPDATE wireguard_peers SET state = 'revoking' WHERE device_id = :id", id=device_id
        )
        dead = _DeadServer()
        one = settings.model_copy(update={"reconciliation_batch_size": 1})
        await run_reconciliation(factory, dead, one, _key_material())
        assert dead.asked == [f"{codes[1]}.internal", f"{codes[0]}.internal"]
        await execute(
            "UPDATE wireguard_peers SET state = 'active' WHERE device_id = :id AND "
            "vpn_server_id = (SELECT id FROM vpn_servers WHERE code = :code)",
            id=device_id,
            code=codes[1],
        )
        # And not every few seconds for ever.
        await execute(
            "UPDATE wireguard_peers SET updated_at = now() - interval '11 minutes' "
            "WHERE device_id = :id",
            id=device_id,
        )
        assert not await credentials_awaiting_removal(factory)

        # Taken off, and the server returns: connecting makes a new key.
        for table in ("wireguard_peers", "device_protocol_credentials"):
            await execute(
                f"UPDATE {table} SET state = 'revoked', revoked_at = now() "  # noqa: S608
                "WHERE device_id = :id AND state = 'revoking'",
                id=device_id,
            )
        await topology.set_vpn_server_state(**change, state=ServerState.ACTIVE, request_id=uuid4())
        await connect(codes[0])
        assert await states() == ["active", "active"]

    async def main() -> None:
        try:
            await scenario()
        finally:
            await engine.dispose()

    asyncio.run(main())
