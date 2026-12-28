"""Real-PostgreSQL proof of what the list of users finds: its search box and
its quick filters."""

import asyncio
import os
from datetime import UTC, datetime, timedelta
from typing import cast
from uuid import UUID, uuid4

import pytest
from sqlalchemy import text

from nebula_api.auth.redis_state import RedisAuthState
from nebula_api.db.engine import create_database_engine, create_session_factory
from nebula_api.settings import Settings
from nebula_api.user_management.service import UserManagementService, UserView

NOW = datetime.now(UTC)


@pytest.mark.skipif(
    not os.environ.get("NEBULA_DATABASE_URL"), reason="PostgreSQL is not configured"
)
def test_search_and_quick_filters() -> None:
    engine = create_database_engine(os.environ["NEBULA_DATABASE_URL"])
    service = UserManagementService(
        create_session_factory(engine),
        cast(RedisAuthState, None),
        Settings(env="test"),
        clock=lambda: NOW,
    )
    unique = uuid4().hex[:10]
    # name: state, access ends, allowance ran out
    people: dict[str, tuple[str, datetime | None, datetime | None]] = {
        "plain": ("active", None, None),
        "soon": ("active", NOW + timedelta(days=6), None),
        "sooner": ("active", NOW + timedelta(days=1), None),
        "later": ("active", NOW + timedelta(days=30), None),
        "disabled_soon": ("disabled", NOW + timedelta(days=1), None),
        "ended": ("active", NOW - timedelta(days=1), None),
        "spent": ("active", None, NOW),
    }
    ids = {name: uuid4() for name in people}

    async def scenario() -> None:
        async def found(
            search: str | None = None,
            view: UserView | None = None,
            online: set[UUID] | None = None,
        ) -> list[str]:
            page = await service.list_users(
                state=None, search=search, view=view, limit=200, offset=0, online=online
            )
            names = {user_id: name for name, user_id in ids.items()}
            return [names[item.id] for item in page.items if item.id in names]

        async with engine.begin() as connection:
            for name, (state, expires_at, exhausted_at) in people.items():
                await connection.execute(
                    text(
                        "INSERT INTO users (id, email, email_normalized, username, "
                        "username_normalized, password_hash, state, device_limit, activated_at, "
                        "expires_at, quota_exhausted_at) VALUES (:id, :email, :email, :username, "
                        ":username, 'hash', :state, 3, now(), :expires_at, :exhausted_at)"
                    ),
                    {
                        "id": ids[name],
                        "email": f"{name}-{unique}@example.com",
                        "username": f"{name}{unique}",
                        "state": state,
                        "expires_at": expires_at,
                        "exhausted_at": exhausted_at,
                    },
                )
        try:
            assert await found(f" LATER-{unique}@EX ") == ["later"]
            assert await found(f"later{unique}") == ["later"]
            assert len(await found(unique)) == len(people)
            # Matched as written, not as a pattern.
            assert await found(f"later%{unique}") == []
            assert await found(f"later_{unique}") == []

            assert await found(view="ending") == ["sooner", "soon"]
            assert await found(view="ended") == ["ended"]
            assert await found(view="spent") == ["spent"]
            assert await found(view="online", online={ids["plain"]}) == ["plain"]
            assert await found(view="online", online=set()) == []
            assert await found(search=unique, view="spent") == ["spent"]
        finally:
            await engine.dispose()

    asyncio.run(scenario())
