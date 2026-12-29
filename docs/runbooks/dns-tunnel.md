# The DNS tunnel (server side)

A last resort for when every TCP and UDP route is blocked but DNS queries
still get out through resolvers inside Iran. Slow (tens of kbit/s up to
about 1 Mbit/s): for messages and the app's sign-in, not video. The design is
ADR 0004, "2026-11-05 revision"; this page is the server half. The app half
(resolver scanning, the engine, the last-resort offer) comes separately.

## How it fits together

```
phone -> ISP resolver -> ... -> NS for t1/s1/r1.<domain> = this server, port 53
      -> nebula-dnsrouter (CottenRouter) on port 53, routing by name to
         CottenDNS 127.0.0.1:5310, StormDNS 127.0.0.1:5311, Soar 127.0.0.1:5312
      -> 127.0.0.1:8453, this server's VLESS Encryption inbound, only
```

- **Per server.** Any server can have its own tunnel, with up to four names
  (the first is used, the rest are backups, e.g. on another domain). The
  control plane keeps each server's names and key (`dns_tunnels` table) and
  tells the server's agent (`POST /v1/dns-tunnel` on the agent); the reconcile
  sweep tells every agent again (`nebula-api push-dns-tunnels`), so a rebuilt
  server or a missed push catches up within 15 minutes.
- **Fixed target.** CottenDNS forwards every connection to the VLESS
  Encryption inbound and nowhere else. The tunnel key alone reaches nothing:
  the app still needs its Nebula credential there, so revocation and
  allowances work as on any other route, and the traffic is encrypted twice.
- **Encryption.** AES-256-GCM only (`DATA_ENCRYPTION_METHOD = 5`,
  `ENCRYPTION_AUTO_DETECT = false`); a 32-hex-character key per server, made
  by the control plane, written by the agent beside the config
  (`/etc/nebula/cottendns/key`, group `nebula-cottendns`, 0640). CottenMax
  (beta, 8-byte tag) has no server switch: Nebula's client never selects it.
- **Install.** `install.sh` installs CottenDNS on every server: a pinned
  release checked by sha256 (`COTTENDNS_VERSION`, also in the offline bundle),
  its own unprivileged user, and a hardened unit whose only capability is
  binding port 53. It runs once the server has names. Where it listens is
  decided by the installer: port 53 on the server's address when nothing else
  has it (the firewall opens 53/udp and 53/tcp), else loopback port 5310
  behind whatever owns 53, which is left alone. It needs VLESS Encryption on
  that server (`--configure`).

## Engines

Three engines carry the tunnel, each under its own name and key; the app
offers them as one "DNS tunnel" family on the server, and the person picks
the one that gets through on their network.

| Engine | Name | Server unit | Key | Licence |
|---|---|---|---|---|
| CottenDNS | `tN` | `nebula-cottendns` | 32 hex characters, AES-256-GCM | MIT |
| StormDNS | `sN` | `nebula-stormdns` | 32 hex characters, AES-256-GCM | MIT |
| Soar | `rN` | `nebula-soar` (Nebula's bridge, `github.com/Parsabrg/soar-bridge`) | Ed25519 seed; apps get the public key | Apache-2.0 (bridge GPL-3.0) |

- **Router.** `nebula-dnsrouter` runs CottenRouter on port 53 of the
  server's address. It forwards each query unchanged (byte for byte) to the
  engine that owns the name, and drops names it does not know. Engines
  listen on loopback only. When port 53 is taken by another program, the
  installer leaves it alone and does not start the router.
- **Fixed target, for every engine.** StormDNS runs in TCP mode with
  `FORWARD_IP`/`FORWARD_PORT` set to the VLESS Encryption inbound. Upstream
  Soar's server dials whatever address the client names, so Nebula runs it
  through its own bridge, which dials only the VLESS Encryption inbound. A
  stranger with a tunnel key reaches nothing.
- **A port per query.** Soar keeps one UDP socket for the whole session, and
  some networks drop the answers to a port after the first handful. The
  bridge's client sends each query from its own port instead
  ([`ports.go`](https://github.com/Parsabrg/soar-bridge/blob/main/ports.go)).
- **Pinned.** StormDNS and CottenRouter come from upstream releases. The
  Soar bridge comes from [its own repository](https://github.com/Parsabrg/soar-bridge),
  which builds it reproducibly. All are checked by sha256 in
  `install.sh`, `tool/server-bundle.sh`, the app's `vendor_plugin.py` and the
  desktop vendor scripts.
- **Panel.** Servers → Manage → DNS tunnel has a field per engine. CLI:
  `nebula-api set-dns-tunnel --engine stormdns|soar ...`. `--default` gives
  a server all three names.
- **Apps.** Android, Windows and Linux carry all three engines (the
  desktop vendor scripts pin StormDNS and the Soar bridge by sha256); a
  desktop build offers only the engines it finds in its runtime folder.
  Older apps keep reading `tunnels` (CottenDNS); newer ones read `engines`.

## Turning it on

**Every new server has one already.** A server that joins, and the first one,
gets the first free `tN` beside the API's name (API at `api.example.org`:
`t1.example.org`, then `t2`...), so it offers every protocol from the start. With a
Cloudflare token the control plane makes its two records too; without one,
Server health → DNS records lists them. Port 53 on the server's address must
be free for it to answer (the installer warns when it is not). Turned off for
servers added later in the panel's **Settings** (DNS tunnel for new servers),
or with `NEBULA_DNS_TUNNEL=off` to the installer. Servers that existed before
keep what they had; give one the default with
`nebula-api set-dns-tunnel --server-code <code> --default`.

Keep tunnel names short (under 20 characters in all). The client puts its data
in what the name leaves of a 253-character query; with a 30-character name it
found no size that worked (`UPLOAD_MTU value=0`) and never connected.

**Admin panel:** Servers → Manage → **DNS tunnel**: type the name (for
example `t1.example.org`) and Save. The dialog then lists the two records to
add at the DNS provider, with a copy button, and checks them: the name is
delegated to this server, and something answers on port 53.

**Admin command** (in the API container), the same:

```sh
nebula-api set-dns-tunnel --server-code <code> --domains t1.example.org
nebula-api set-dns-tunnel --server-code <code> --domains ""   # off
nebula-api set-dns-tunnel --server-code <code> --default      # t-<code>, if it has none
```

**Installer:** `NEBULA_COTTENDNS_DOMAINS=t1.example.org` on the first server
saves the name for that server (once; the panel owns it from then on). A
tunnel set up before this (names in `agent.env`, key in
`/etc/nebula/secrets/cottendns_key`) moves to the control plane with its key
on the next installer run, so apps that hold the key keep working. On a
joined server the installer points to the panel.

**DNS records**, at the DNS provider, both *DNS only* (never proxied):
(the panel's Server health → DNS records lists them with every other record the deployment needs, and checks each one)

| Type | Name | Value |
|---|---|---|
| NS | `t1.example.org` | `ns-t1.example.org` |
| A | `ns-t1.example.org` | the server's address |

The nameserver sits beside the delegated name, not inside it: a zone cannot
hold glue for a name it delegates away.

**Port 53 owned by another program** (another DNS tunnel or router): the
tunnel listens on 127.0.0.1:5310 and that program forwards the tunnel's
names there. For CottenRouter, a rule in `routes` of
`/etc/cottenrouter/config.json`:

```json
{
  "name": "nebula",
  "domains": ["t1.example.org"],
  "backend": "127.0.0.1:5310",
  "tcp_backend": "127.0.0.1:5310"
}
```

Signed-in apps read every server's names, key and server from
`GET /v1/dns-tunnel/` (`tunnels`; the first one also at the top level, for
apps from before there could be several) and keep them for when the API is
out of reach.

## The app (Android)

The app keeps every server's names, key and server from `GET /v1/dns-tunnel/`
in secure storage. It runs the CottenDNS client (`libcottendns_client.so`, from the same
release, pinned in `apps/mobile/third_party_src/vendor_plugin.py`) as a child
process in TCP mode on a random loopback port; Xray's VLESS Encryption
outbound to the named server dials that port, so the person's own credential
still applies. The first name is active, the others standby. Resolvers start
from CottenDNS's Iran list (`assets/dns_tunnel/resolvers_ir.txt`) and are
narrowed by the engine's `-scan-only` run.

People see it as "DNS tunnel (slow, last resort)" under the server it reaches,
last in the list. Automatic and the protocol test leave it out. While it is
connected, the "DNS resolvers" row shows how many resolvers the engine is using
and, on a tap, which.

### Resolvers (Settings > DNS tunnel resolvers)

- **Sets.** "Built-in (Iran)" is CottenDNS's list. People paste their own
  lists and save them as named sets; choosing another set keeps the others,
  and only "Delete this set" removes one.
- **One working list per network:** each mobile carrier (MCC/MNC, no
  permission needed) and Wi-Fi as one (telling Wi-Fi networks apart needs the
  location permission, which the app does not ask for).
- **Test and use** stops at 10 working resolvers, then tests the rest slowly
  in the background until 30 work with at least 10 inside Iran (Iran's ranges
  from Xray's own `geoip.dat`); short of Iranian ones, it also tests the
  built-in list. Progress and Stop are shown.
- **Test the whole list** only on Wi-Fi, never on mobile data.
- A network's list older than a week is retested on connect (at most 30 s),
  and on Wi-Fi when the app opens.

## Checking

The panel's check does both of these from the control plane:

```sh
dig +short NS t1.example.org @1.1.1.1            # the delegation is live
dig @<server address> x.t1.example.org TXT       # something answers on port 53
```

The real test is a phone on each mobile carrier and on home internet with
public resolvers blocked.

Turning it off: empty the name in the panel (or `set-dns-tunnel --domains
""`); the agent stops the server and removes its config and key.
