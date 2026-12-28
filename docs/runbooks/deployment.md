# Deploying to a production server

Read the first section before deploying: it says which files a production
install uses, and which one it must never use.

## Where production actually lives

| | |
| --- | --- |
| Repo checkout | `/opt/nebula`, on `main` |
| Compose project | `nebula-production` |
| Compose file | `/opt/nebula/infrastructure/compose/production.yaml` |
| Environment file | `/etc/nebula/compose.env` |
| Working directory | `/opt/nebula/infrastructure/compose` |

Confirm any of this against the running containers rather than trusting this
file, because the containers are the only thing that cannot be out of date:

```bash
docker inspect nebula-production-api-1 \
  --format '{{range $k,$v := .Config.Labels}}{{$k}}={{$v}}{{"\n"}}{{end}}' \
  | grep compose.project
```

### The trap

**`/opt/nebula/compose.yaml` — the file at the repo root — is not
production.** It is the development compose file. It declares `name: nebula`,
it has services production does not run, and it reads no environment file, so
its `${...:-default}` fallbacks silently supply development credentials.

Using it against this host does one of two things, both bad:

- Without `-p`, it creates a **second, separate stack** called `nebula`, with
  its own empty Postgres. A migration run there reports success having
  migrated nothing that matters. The giveaway is the log: it runs *every*
  migration from `0001`, where a real deploy runs only the new ones.
- With `-p nebula-production`, Compose tries to converge the *development*
  definition onto the live stack. It attempts to recreate the shared network,
  fails because containers are attached to it, and leaves services stopped.
  **This is what caused the outage.**

Always pass all three of `-p`, `--env-file` and `-f`. The rest of this
document abbreviates them:

```bash
cd /opt/nebula/infrastructure/compose
C="docker compose -p nebula-production --env-file /etc/nebula/compose.env -f production.yaml"
```

## Deploying the API, worker and admin

### 1. Back up first, if the release contains a migration

```bash
systemctl start nebula-backup.service
journalctl -u nebula-backup.service -n 5 --no-pager
```

Writes `nebula-backup-<timestamp>.tar.gz.age`, age-encrypted, to the
configured B2 bucket. `backup.sh` reads the same compose file and env file
this runbook names -- it is worth reading if you ever doubt those paths.

### 2. Pull

```bash
git -C /opt/nebula pull --ff-only
```

Note what this does immediately, before any container is touched: the VPN
agent's virtualenv is an **editable install** pointing at
`/opt/nebula/services/vpn-agent/src`, so pulling changes the agent's code on
disk at once. It keeps running the old code only until something restarts it.

### 3. Build

```bash
$C build api worker admin migrate
```

**`migrate` is its own image tag even though it builds from `services/api`.**
Building `api` alone does not rebuild it, so it keeps a stale set of
migrations, and `alembic upgrade head` then finds nothing to do and **exits
0**. That looks exactly like success. If a migration you expect does not
appear in the log, this is why -- name it explicitly, as above.

It used to sit behind a `tools` profile and be run by hand. It no longer
does: `docker compose up -d` has to take a fresh host all the way to a
working deployment, which it cannot do if the schema step is one an operator
has to know about. `api` now waits for it to *complete*, not merely start.

### 4. Migrate

`up -d` runs this for you. Run it explicitly when you want to read the
output before anything is recreated.

```bash
$C run --rm --no-TTY migrate
docker exec nebula-production-postgres-1 \
  psql -U postgres -d nebula -tAc "select version_num from alembic_version"
```

Read the output. A real upgrade names the revision:

```
INFO [alembic.runtime.migration] Running upgrade 20260903_0009 -> 20260906_0010, ...
```

Silence between "Will assume transactional DDL" and the exit means nothing
ran. Check the head afterwards regardless.

### 5. Recreate the containers

```bash
$C up -d --force-recreate --no-deps api worker admin usage
```

`usage` is built from the API's image. Leaving it out of this line leaves the
previous release enforcing allowances.

`--no-deps` keeps Compose away from Postgres and Redis, which do not need
restarting for an application release and are the two things worth not
disturbing.

### The unavoidable 503 window

The API asserts the schema is at exactly the revision its code expects
(`SCHEMA_HEAD` in `nebula_api/db/schema.py`), so between step 4 and step 5 the
running API sees a database ahead of itself and `/readyz` returns 503. That is
correct behaviour, not a fault. Keep the gap short and do not stop halfway.

Migrating first is still the right order: the migrations in this repo are
additive or renames, so the new schema serves the old code, and the reverse is
not guaranteed.

### 6. Verify

```bash
docker exec nebula-production-api-1 python -c "import urllib.request as u; print(u.urlopen('http://127.0.0.1:8000/readyz').status)"   # 200
curl -s -o /dev/null -w '%{http_code}\n' https://api.example.org:8444/readyz    # 404 from outside, on purpose
curl -s -o /dev/null -w '%{http_code}\n' https://api.example.org:8444/v1/servers/  # 401
curl -s -o /dev/null -w '%{http_code}\n' https://panel.example.org/             # 200
```

`401` on `/v1/servers/` is the healthy answer: the request reached the
application and was refused for want of a session. A `404` on a route you just
shipped means the container is still on the old image.

`:8445` serves only `/v1/`, so `/healthz` returns 404 there. That is expected;
test `:8445` with a `/v1/` path.

## What the API container does on every start

Its entrypoint prepares the installation before starting the server, and it
runs on every start rather than only the first -- a restart, a redeploy and a
crash loop all arrive there identically and it cannot tell them apart. So each
step checks whether it is already done:

- the deployment identity is generated only if there is none. A second one
  would orphan every enrolled node while looking like a clean install, which
  is why the database holds a unique index admitting exactly one row.
- the deployment secret is generated only if absent, and never replaced. It
  signs node enrolment tokens, so replacing it invalidates outstanding
  enrolments with no error anywhere.
- an existing administrator is left alone; somebody may have changed that
  password.

It waits for the database to be reachable *and* at the expected schema
revision first, because its own bootstrap writes a row into a table the
migration creates.

```bash
docker exec nebula-production-api-1 nebula-api initialize      # safe to rerun
docker exec nebula-production-api-1 nebula-api check-database  # exit 0 when ready
```

`NEBULA_SKIP_INITIALIZATION=true` starts the server without any of it.

### The state volume

`nebula-state` holds what the installation generates for itself -- today the
deployment secret. It is deliberately separate from `/etc/nebula/secrets`,
which holds operator-provided key material and is mounted **read-only**: that
separation is what lets the container generate its own secrets without the
directory holding the JWT and encryption keys being writable by the service
that reads them.

**Losing `nebula-state` invalidates every outstanding node enrolment.** Back it
up alongside the database.

## Deploying the VPN agent

The agent is not a container. Its virtualenv at `/opt/nebula-vpn-agent/.venv`
is an editable install of `/opt/nebula/services/vpn-agent/src`, so the pull in
step 2 is the deployment and this is only the restart:

```bash
systemctl restart nebula-vpn-agent
systemctl status nebula-vpn-agent --no-pager
journalctl -u nebula-vpn-agent -n 30 --no-pager
```

The restart is also how a change to the *shape* of the served config is
deployed. Provisioning only writes `/etc/nebula/xray/config.json` when the
client set changes, so a release that renders the file differently -- a new
block, a new field per client -- used to sit dormant until some unrelated user
happened to provision. The agent now re-renders at startup when what it would
write differs from what is being served, which means a restart can reload Xray
and restart Hysteria2. Both are brief, and a restart that changes nothing
reloads nothing.

Confirm it took, rather than assuming, when the release changed the rendering:

```bash
stat -c '%y' /etc/nebula/xray/config.json   # should be the restart, not older
```

A failed re-render is logged and swallowed -- the agent keeps serving the
config it already had rather than refusing to start -- so the journal is the
only place it appears.

### Changing clients without restarting Xray or Hysteria2

By default every connect and disconnect restarts `nebula-xray`, which drops
every connection on the server, and every Hysteria2 connect and disconnect
restarts `nebula-hysteria` too. With `NEBULA_XRAY_LIVE_CLIENT_UPDATES=true`
(which `install.sh` sets on every server it installs or joins, and on a
rerun where it is not set yet):

- **Xray:** the agent adds and removes clients through Xray's API, and restarts
  only for anything else -- or when a removed client's connection is still
  carrying traffic, which removal alone does not stop.
- **Hysteria2:** its config lists no clients. It asks the agent about each new
  connection instead (`auth.type: http`, answered on `127.25.41.4:25415`), so
  the file never changes for a client, and a removed client is closed with
  Hysteria's own `/kick`. Its traffic stats listen on `127.25.41.4:25413`.

  The catch: **new Hysteria2 connections need the agent running** to be let in.
  Connections already made carry on while it restarts, and a new one fails
  until it is back -- seconds, for a deploy.

That setting turns on Xray's `HandlerService`, which can add users and whole
inbounds, and the API has no authentication. Anything on this host that can
reach it could open a proxy to the world. The API gets
a loopback address of its own (all of 127.0.0.0/8 is local). If anything untrusted runs on the same host, such as a CI runner, **refuse it
that address first**: a systemd `IPAddressDeny=` on its unit and on its user's
slice covers both ways it can reach the API.

Turn it on in `/etc/nebula/agent.env`:

   ```bash
   NEBULA_XRAY_API_HOST=127.25.41.4
   NEBULA_XRAY_LIVE_CLIENT_UPDATES=true
   ```

   and `systemctl restart nebula-vpn-agent`. The API moving is a change to the
   config's shape, so the agent's startup re-render restarts Xray once, and
   Hysteria2 once for its switch to HTTP auth. After that, a connect should
   leave `journalctl -u nebula-xray -u nebula-hysteria` quiet.

   Measured: a 20 MB download on the
   phone ran to completion while another client was added and removed, with
   Xray's PID unchanged. A client removed mid-download on the server kept
   its connection for 22 seconds, until the agent saw its counters move and
   restarted Xray, which closed it. A download through a removed client can
   appear to carry on for a few seconds more: that is data already in local
   socket buffers, not traffic still being served.

Client labels in the served config are a SHA-256 digest of each client's UUID,
not the UUID, whether or not this is on: Xray reports them to anything that can
reach its API, and for VLESS the UUID is the credential.

### Shadowsocks-2022

A raw TCP+UDP inbound with no TLS, beside the VLESS transports. Its traffic
looks random, so it can pass a network that stalls TLS to the same address.
Off unless enabled:

```bash
# /etc/nebula/agent.env
NEBULA_XRAY_SS2022_ENABLED=true
NEBULA_XRAY_SS2022_PORT=8451
NEBULA_XRAY_SS2022_SERVER_KEY=...   # openssl rand -base64 16, never rotate casually:
                                    # every client's password contains it
```

```bash
ufw allow 8451 comment 'nebula shadowsocks-2022'   # TCP and UDP
systemctl restart nebula-vpn-agent
docker compose ... exec api nebula-api seed-ss2022-protocol
docker compose ... exec api nebula-api enable-server-capability --server-code <code> --protocol-profile-code shadowsocks-2022
docker compose ... exec api nebula-api enable-server-capability --server-code <code> --protocol-profile-code shadowsocks-2022-adblock
```

Each client's key is its UUID's 16 bytes, so nothing new is stored. Its users
are added and removed live through Xray's API like VLESS (checked against
Xray 26.3.27: `adu`, `inbounduser` and `rmu` all handle them). The tunnel
always dials `NEBULA_XRAY_PUBLIC_HOST` directly; there is no TLS to front.

### VLESS Encryption and VMess

Two more direct profiles with their own encryption and no TLS. Like
Shadowsocks-2022 they pass some networks and not others; where none does, a
CDN route is the one to use.

```bash
xray vlessenc    # use the ML-KEM-768 pair it prints
# /etc/nebula/agent.env
NEBULA_XRAY_VLESSENC_ENABLED=true
NEBULA_XRAY_VLESSENC_DECRYPTION=mlkem768x25519plus....
NEBULA_XRAY_VLESSENC_ENCRYPTION=mlkem768x25519plus....
NEBULA_XRAY_VMESS_ENABLED=true          # 8454 raw, 8455 WebSocket (/vw)
```

```bash
ufw allow 8453/tcp; ufw allow 8454/tcp; ufw allow 8455/tcp
systemctl restart nebula-vpn-agent
docker compose ... exec api nebula-api seed-direct-protocols
# then enable-server-capability for vless-enc, vmess-raw, vmess-ws and their -adblock siblings
```

The API never routes these through the CDN: it carries TLS only.

### What the pull does not deploy

An editable install links the *source tree*, not the package metadata. So a
pull updates every module the agent already imports, and updates nothing else:

- **new dependencies** are not installed
- **new commands** do not exist, because console scripts are written into
  `.venv/bin` at install time and nowhere else

Both fail in the same confusing way -- the code is plainly there in
`/opt/nebula/services/vpn-agent/src`, and the thing that uses it is missing.
`nebula-agent-enroll` shipped, was pulled onto this host by the deploy, and
was still `command not found` when the first node enrolment was attempted an
hour later -- for exactly this reason. The `cryptography` it imports was
missing too.

So reinstall whenever a release adds either, which the diff will show as a
change to `pyproject.toml`:

```bash
/opt/nebula-vpn-agent/.venv/bin/pip install -e /opt/nebula/services/vpn-agent
ls /opt/nebula-vpn-agent/.venv/bin/ | grep nebula   # the commands that now exist
```

Reinstalling does not restart anything, so it is safe to run against a live
agent: the running process keeps the modules it already loaded, and picks the
rest up at the next restart. Running it when nothing changed is a no-op.

The agent writes `/etc/nebula/xray` and `/etc/nebula/hysteria`, both of which
must be in its unit's `ReadWritePaths`. `ProtectSystem=strict` makes anything
absent from that list read-only, and the failure is a provisioning error with
`OSError: [Errno 30] Read-only file system` buried in the journal, not a
startup failure -- so it only shows up when a user tries to connect. That is
how Hysteria2 was broken for several days.

## Host firewall for the transports

Xray dials on tunnelled clients' behalf as the `nebula-xray` user, so the
host refuses that user any *new* connection to this host and the local
networks -- the same ranges as `services/vpn-agent/src/nebula_agent/drivers/egress.py`.
Replies on connections nginx and the agent open to Xray are not new, so they
pass. It lives in ufw's own files, above ufw's blanket loopback accept, so a
reload or a reboot keeps it:

```bash
# /etc/ufw/before.rules, directly above "-A ufw-before-output -o lo -j ACCEPT"
-A ufw-before-output -m owner --uid-owner nebula-xray -m conntrack --ctstate NEW -d 127.0.0.0/8 -j REJECT
# ... and likewise for 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 169.254.0.0/16
#     172.16.0.0/12 192.0.0.0/24 192.168.0.0/16 198.18.0.0/15
# /etc/ufw/before6.rules, above "-A ufw6-before-output -o lo -j ACCEPT":
#     ::1/128 fc00::/7 fe80::/10 with ufw6-before-output
ufw reload
sudo -u nebula-xray bash -c 'echo > /dev/tcp/127.0.0.1/8000'   # must be refused
```

Hysteria2 runs as root, so this cannot cover it; its ACL and resolver do
(tested 2026-10-15). A local service the transports must reach -- such as a
resolver on loopback -- needs its own narrow `ACCEPT` above these lines.

With Nebula's own resolver deployed (infrastructure/adguard/README.md),
one exception goes above those rejects: `nebula-xray` may reach
`127.0.0.1` port 5354 (UDP and TCP), the resolver's published port, and
nothing else on this host.

## Systemd units are not deployed by the pull

`/opt/nebula/infrastructure/systemd/` holds the unit files, and nothing copies
them anywhere. A release that changes a unit -- adding an `ExecStart` line to
the reconciliation sweep, widening `ReadWritePaths` -- changes the file in the
checkout and leaves the running system untouched.

Diff before assuming they match:

```bash
for unit in /opt/nebula/infrastructure/systemd/*; do
  diff -q "$unit" "/etc/systemd/system/$(basename "$unit")" 2>/dev/null     || echo "differs or missing: $(basename "$unit")"
done
```

Install the ones that changed, then reload:

```bash
cp /opt/nebula/infrastructure/systemd/nebula-reconcile.service /etc/systemd/system/
systemctl daemon-reload
```

`systemctl daemon-reload` is required -- without it systemd keeps running the
version it parsed at boot, and the file on disk saying the right thing is no
evidence at all.

## If a deploy goes wrong

Containers stopped by a failed Compose command can be started directly,
bypassing Compose's convergence logic entirely:

```bash
docker start nebula-production-postgres-1
docker start nebula-production-redis-1 nebula-production-api-1 \
             nebula-production-worker-1 nebula-production-admin-1
```

Check network attachment afterwards. A container Compose detached mid-failure
comes back with no networks, and the API then cannot resolve `postgres`:

```bash
docker inspect nebula-production-postgres-1 \
  --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}'
docker network connect --alias postgres \
  nebula-production_backend nebula-production-postgres-1
```

The alias matters: services address each other by Compose service name, so a
reattached container without `--alias postgres` is reachable by IP and by
nothing the application actually asks for.

To roll a migration back, every migration in this repo implements
`downgrade()`:

```bash
$C run --rm --no-TTY migrate alembic -c /app/alembic.ini downgrade -1
```

Restore from backup only if a downgrade cannot do it -- the archive is
age-encrypted and needs the operator's private key. How: [Restoring from a backup](#restoring-from-a-backup).

## Restoring from a backup

`install.sh --restore` rebuilds a lost control plane on a fresh server from
one backup: configuration, keys, the installation's identity (node CA,
agent client certificate) and the database. It refuses a server that already
has an installation, and a joined VPN server.

### What to bring

Neither is on any server, and neither can be recovered from the backup
itself:

1. **The backup key**: the `AGE-SECRET-KEY-1...` line whose public half is
   `NEBULA_BACKUP_AGE_RECIPIENT` in `backup.env`. Check a key before relying
   on it: `age-keygen -y <key file>` must print that public half.
2. **Access to the off-site bucket**: the bucket's own console login (the
   download works from the browser, before the new server has any tools),
   or a read-only application key for it. The key the server uploads with lives
   in `/etc/nebula/secrets` and in the encrypted backup, so with the server
   gone it is out of reach until the backup is open.

### Steps

On a fresh server with Ubuntu 24.04 or Debian 12, or newer, in a clone of this repository:

```bash
aws s3 cp --endpoint-url <bucket endpoint> s3://<bucket>/nebula-backup-<time>.tar.gz.age .
head -c 21 nebula-backup-<time>.tar.gz.age; echo     # age-encryption.org/v1
sudo NEBULA_BACKUP_KEY_FILE=/root/backup-key.txt ./install.sh --restore nebula-backup-<time>.tar.gz.age
shred -u /root/backup-key.txt
```

Without `NEBULA_BACKUP_KEY_FILE` it asks for the key on the terminal and
keeps no copy. Then point the API and panel names at the new address (see
[dns-records.md](dns-records.md)), and check: the panel signs in, Server health lists every
server as reachable, `docker exec nebula-production-usage-1 nebula-api
collect-usage` prints `0 unreachable`, and an app signs in and connects.

### Drills

A restore drill proves the key and the bucket still open a backup.

**Not safe on a second server yet.** A restored copy holds production's
identity and acts on it at once:

- `install.sh` itself runs `nebula-api dns-records --apply` with the restored
  Cloudflare token, which points the production names at the drill server's
  address. Blocking outbound traffic does not stop it reliably: the token's
  API shares Cloudflare's addresses with the image and package downloads the
  install needs.
- Its `usage` and reconcile timers call every server's agent (port 9443) as
  the control plane, and push relays.
- Its worker sends mail; its backup timer uploads to the same bucket and
  deletes copies past their retention.

Until `--restore` has a drill mode that skips these, run a full drill only
when production may be repointed anyway (a real move), or after removing the
Cloudflare token in the panel and putting it back afterwards. Even then block
outbound port 9443 and the production servers' addresses before the restore,
and stop `nebula-backup.timer`, the reconcile and prune timers and the
`worker` and `usage` containers right after it. Check the drill server with
the panel's name pointed at it in `/etc/hosts` (or `curl --resolve`), not
through DNS. This recipe has not been run end to end.

The drill server needs room for the images and the database (several
GB; check `df -h /`), and must be wiped first (`--uninstall`): a joined server's agent
and keys are refused.

## Adding a server

From the panel: **Server health → Add server**. Name it, and run the command
it shows on the new machine, in a clone of this repository:

```bash
sudo ./install.sh --join https://api.example.com:8444 --token v1....
```

It installs only the VPN half (Xray, Hysteria2, WireGuard, the agent, a
certificate for the server's own name), opens the agent's port 9443 to the
control plane's address alone, enrols, and enables the protocols it serves.
Assign it to users from their pages. A token works once, for half an hour.

With a CDN route configured (`NEBULA_CDN_HOST`), set `NEBULA_CDN_SERVERS` in
`compose.env` to the code of the server the CDN name points at, before a
second server joins: otherwise the second server's tunnels are sent through
the first one's CDN name and carry nothing.

### Installs older than enrolment: one certificate authority

An install set up before enrolment existed has its control-plane-to-agent
trust on a hand-made CA (`NEBULA_AGENT_TRUSTED_CA_FILE` and the two client
files in `compose.env`), while enrolment signs joined servers with the node
CA in `nebula-state`. The control plane then refuses every joined server
(`certificate verify failed: self-signed certificate in certificate chain`
in the `usage` container's log). Move the install onto the node CA once:

1. Back up `/etc/nebula/secrets/agent_*` and `compose.env`.
2. Issue the local agent a certificate from the node CA, inside the API
   container: `create_certificate_request` and `sign_node_certificate` from
   `nebula_api.pki`, with the agent's addresses (the backend gateway
   `172.30.101.1`, the public IP and name) as hostnames. Write the
   certificate, key and node CA certificate over `agent_tls_cert`,
   `agent_tls_key` and `agent_ca` (root:nebula-secrets, 0640).
3. Delete the three `NEBULA_AGENT_*_FILE` lines from `compose.env` and
   recreate `api` and `usage`: `initialize` issues their client identity from
   the node CA ("client: issued now").
4. `systemctl restart nebula-vpn-agent`.
5. Check with a single pass, which always prints its result:
   `docker exec nebula-production-usage-1 nebula-api collect-usage` must say
   `0 unreachable`. (The running poller logs only failures and changes.)

Users' tunnels keep running throughout; only the control plane's calls to
its agents pause for the seconds between steps 3 and 4.

### Certificate usage: one end of the agent link each

Since 2026-10-30 an agent's certificate is issued for server use only and the
control plane's for client use only (`sign_node_certificate(usage=...)`).
OpenSSL then refuses a server's certificate presented as a client
("unsuitable certificate purpose"), so a server that is taken over cannot call
the other servers' agents as the control plane.

Certificates issued before then carry both usages. Since 2026-10-31 the
control plane also has a CA of its own that agents trust instead of the node
CA, so even those stop working as callers. Moving an existing installation
over, step by step: [agent-certificates.md](agent-certificates.md).

