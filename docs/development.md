# Development guide

How to build, run and check Nebula from a checkout. What each part does is in
[architecture.md](architecture.md); running a real server is in
[the runbooks](runbooks/).

| Path | What it is |
| ---- | ---------- |
| `services/api` | The control plane's API (FastAPI, PostgreSQL, Redis) and its `nebula-api` CLI |
| `services/worker` | Sends email from the API's outbox |
| `services/vpn-agent` | Runs on each VPN server and sets up WireGuard, Xray and Hysteria2 for the control plane |
| `services/uptime-monitor` | A Cloudflare Worker that checks the API from outside and emails when it is down |
| `apps/admin` | The admin panel (Next.js) |
| `apps/mobile` | The app for Android, Windows, Linux and macOS (Flutter) |
| `install.sh` | Installs a control plane, or joins a VPN server to one |

## Pinned toolchain

| Tool    | Version |
| ------- | ------- |
| Python  | 3.14.6  |
| Node.js | 24.18.0 |
| npm     | 11.18.0 |
| Flutter | 3.44.0  |
| Dart    | 3.12.0  |

The root `.tool-versions`, `.python-version`, and `.nvmrc` files are the source of
truth for developer and CI tool versions. Direct application dependencies are
exactly pinned; the admin dependency graph is committed in `package-lock.json`.
Each Python service's full dependency set, with hashes and the build backend, is
in its `requirements.lock`, made by `make locks` from `pyproject.toml`; the
images and `install.sh` install only from it (`--require-hashes`), and CI fails
when a lock no longer matches. After changing a dependency (Dependabot's bumps
included), run `make locks` and commit the result.

## Bootstrap

On a Unix-like development host with the pinned tools installed:

```sh
python -m venv .venv
. .venv/bin/activate
make bootstrap
make check
```

On Windows, activate `.venv\Scripts\Activate.ps1` and run the commands from the
`Makefile` directly if GNU Make is unavailable.

The app's builds for each platform, and how releases are signed, are in
[apps/mobile/README.md](../apps/mobile/README.md) and
[runbooks/client-release.md](runbooks/client-release.md).

## Local stack

Copy `.env.example` to `.env` only for local development, then run:

```sh
make compose-smoke
```

Compose starts PostgreSQL with separate least-privilege application and migration
roles. A one-shot `migrate` service upgrades the schema before the API starts. The
application role cannot perform schema migrations.

The stack exposes only loopback development ports:

- admin shell: `http://127.0.0.1:3000`
- API probes: `http://127.0.0.1:8000/healthz` and `/readyz`
- Mailpit: `http://127.0.0.1:8025`

PostgreSQL, Redis, the mock VPN agent, and the email worker stay on an internal
Docker network. The agent container is read-only, drops every Linux capability, has
no host mounts, and exposes only health probes. It cannot provision a tunnel or
execute commands. The worker has no exposed port; submit an account request through
the API and check Mailpit's web UI to see it deliver review, activation, and
rejection email.

Stop the stack with `make compose-down`. Local named volumes contain disposable
development data and must never be treated as backups.

## Database lifecycle

Set `NEBULA_DATABASE_URL` to the application-role connection and
`MIGRATION_DATABASE_URL` to the migration-role connection. Both URLs must use the
`postgresql+psycopg` driver. Then run migrations from the repository root:

```sh
make db-upgrade
make db-check
```

Tests never write to that database. With `NEBULA_DATABASE_URL` set, the API's
test run creates a throwaway database on the same server through
`POSTGRES_ADMIN_URL` (a role that may create databases), migrates it with the
migration role, runs there and drops it; it stops if `POSTGRES_ADMIN_URL` is
missing.

`db-upgrade` applies the checked-in Alembic revisions. `db-check` rejects model
changes that are missing a migration. The `/readyz` endpoint succeeds only when it
can query PostgreSQL and the recorded schema revision exactly matches the
application's expected head.

Create the sole initial owner only after migrations are current:

```sh
cd services/api
nebula-api seed-admin --email admin@example.com
```

The command accepts the password only through two hidden prompts on an interactive
terminal. It never accepts a password argument or environment variable, refuses to
replace an existing owner, and records the creation in the audit log in the same
transaction.

Further admins are added by an owner on the panel's Admins page, which hands
out a one-time password; the new admin sets up an authenticator at first sign-in.

## Quality gates

- Python: Ruff lint/format, strict mypy, pytest, and coverage thresholds for each
  service independently.
- Admin: Prettier, ESLint, strict TypeScript, Vitest with a coverage minimum over
  every source file (`vitest.config.ts`), production Next.js build, and
  `npm audit` for production dependencies.
- Mobile: Dart format, Flutter analyze, and Flutter widget tests.
- Database: empty-database upgrade, schema-head verification, downgrade/upgrade
  smoke coverage where safe, and PostgreSQL constraint checks.
- Infrastructure: Compose model validation plus a build-and-health smoke test.
- Installer: `install.sh` runs on a fresh Ubuntu 24.04 runner (self-signed
  certificate, names in `/etc/hosts`), then again, and the rerun must leave the
  configuration and every secret unchanged (`.github/workflows/install.yml`);
  every shell script passes `shellcheck -S warning`. `--join` is not covered.
- Supply chain: dependency review, Dependabot, Gitleaks, and Trivy image scans.
- Code scanning: CodeQL (GitHub's default setup, configured in the repository's
  settings rather than a workflow file) for Python, TypeScript and the workflows.

GitHub Actions have read-only default permissions and third-party actions are
pinned to full commit SHAs. Production secrets never go into CI or local Compose:
local Compose uses the placeholders in `.env.example`, and a real server's
secrets are made by `install.sh` in `/etc/nebula/secrets`.
