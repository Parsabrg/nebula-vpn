"""Database tests run in a throwaway database, never the one configured.

The integration tests create servers, users and devices and do not remove
them: they commit through the services' own sessions, and the concurrency
tests need several real transactions at once, so a rolled-back transaction
cannot hold them. Pointed at a development database, a run left dozens of
fake servers and accounts in it.

So when NEBULA_DATABASE_URL is set, the run creates a fresh database on the
same server (POSTGRES_ADMIN_URL, a role that may create databases), gives it
the grants infrastructure/postgres/001-create-roles.sh gives the real one,
migrates it as the migrator, points both URLs at it, and drops it at the end.

Done in pytest_configure, before collection: test modules import
nebula_api.main, which builds the app from the environment on import.
"""

import os
import subprocess
import sys
from pathlib import Path
from uuid import uuid4

import psycopg
import pytest
from psycopg import sql
from sqlalchemy.engine import make_url

_API_ROOT = Path(__file__).resolve().parents[1]
_RUNTIME_ROLE = "nebula_app_runtime"
_created: dict[str, str] = {}


def _with_database(url: str, database: str) -> str:
    return make_url(url).set(database=database).render_as_string(hide_password=False)


def pytest_configure(config: pytest.Config) -> None:
    app_url = os.environ.get("NEBULA_DATABASE_URL")
    if not app_url or "NEBULA_TEST_DATABASE" in os.environ:
        return
    admin_url = os.environ.get("POSTGRES_ADMIN_URL")
    migration_url = os.environ.get("MIGRATION_DATABASE_URL")
    if not admin_url or not migration_url:
        pytest.exit(
            "NEBULA_DATABASE_URL is set, so database tests run in a throwaway database: "
            "also set POSTGRES_ADMIN_URL (a role that may create databases) and "
            "MIGRATION_DATABASE_URL, or unset NEBULA_DATABASE_URL to skip them.",
            returncode=4,
        )
    name = f"nebula_test_{uuid4().hex[:12]}"
    migrator = make_url(migration_url).username or ""
    with psycopg.connect(admin_url, autocommit=True) as connection:
        connection.execute(sql.SQL("CREATE DATABASE {}").format(sql.Identifier(name)))
    _created["admin_url"] = admin_url
    _created["name"] = name
    plain_admin = make_url(admin_url).set(database=name).render_as_string(hide_password=False)
    with psycopg.connect(plain_admin, autocommit=True) as connection:
        for statement in (
            "REVOKE CREATE ON SCHEMA public FROM PUBLIC",
            "ALTER SCHEMA public OWNER TO {migrator}",
            "GRANT CONNECT ON DATABASE {database} TO {migrator}, {runtime}",
            "GRANT USAGE ON SCHEMA public TO {runtime}",
            "ALTER DEFAULT PRIVILEGES FOR ROLE {migrator} IN SCHEMA public "
            "GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO {runtime}",
            "ALTER DEFAULT PRIVILEGES FOR ROLE {migrator} IN SCHEMA public "
            "GRANT USAGE, SELECT ON SEQUENCES TO {runtime}",
        ):
            connection.execute(
                sql.SQL(statement).format(
                    migrator=sql.Identifier(migrator),
                    database=sql.Identifier(name),
                    runtime=sql.Identifier(_RUNTIME_ROLE),
                )
            )
    os.environ["NEBULA_DATABASE_URL"] = _with_database(app_url, name)
    os.environ["MIGRATION_DATABASE_URL"] = _with_database(migration_url, name)
    # Marks the run, so a nested pytest (a test that runs one) reuses it.
    os.environ["NEBULA_TEST_DATABASE"] = name
    migrated = subprocess.run(  # noqa: S603 -- this interpreter, fixed arguments
        [sys.executable, "-m", "alembic", "upgrade", "head"],
        cwd=_API_ROOT,
        check=False,
        capture_output=True,
        text=True,
    )
    if migrated.returncode != 0:
        pytest_unconfigure(config)
        pytest.exit(f"migrating the test database failed:
{migrated.stderr[-2000:]}", 4)


def pytest_unconfigure(config: pytest.Config) -> None:
    del config
    if not _created:
        return
    with psycopg.connect(_created["admin_url"], autocommit=True) as connection:
        connection.execute(
            sql.SQL("DROP DATABASE IF EXISTS {} WITH (FORCE)").format(
                sql.Identifier(_created["name"])
            )
        )
    _created.clear()
