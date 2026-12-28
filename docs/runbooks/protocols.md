# The standard protocol set

Every server offers the same set, so a user who moves between servers or
relays finds the same choices, and a block on one protocol leaves the others.
`install.sh` turns it on for a new install or join; `--configure` changes it.

| Name in `NEBULA_PROTOCOLS` | Protocol | What it is for |
|---|---|---|
| `reality` | VLESS REALITY, Vision and XHTTP | Looks like TLS to a borrowed site; needs no domain. See vless-reality.md |
| (always on) | VLESS XHTTP + TLS | The one that goes through a CDN with ECH when the server's address is blocked |
| `ws` | VLESS WebSocket + TLS | Also passes Cloudflare; a fallback for XHTTP |
| `grpc` | VLESS gRPC + TLS | Also passes Cloudflare |
| `tcp` | VLESS raw TCP + TLS | Simple and fast; carries well through relays |
| `hysteria` | Hysteria2, Salamander and port hopping | Fastest where UDP gets through |
| `ss2022` | Shadowsocks-2022 | Fast on home lines; no TLS |
| `vlessenc` | VLESS Encryption | Post-quantum, no TLS; what the DNS tunnel forwards into |
| (always on) | WireGuard | App only; share links cannot carry it |

Also offered, not per server: the DNS tunnel (dns-tunnel.md, on servers with
a delegated name) and WARP inside Xray (from the app).

Left out: VMess (`vmess`) -- older and weaker than VLESS, which every client
has. It can still be turned on with `--configure`.

## Changing it

On the server:

```bash
sudo ./install.sh --configure                       # asks, protocol by protocol
sudo NEBULA_PROTOCOLS="grpc ws tcp hysteria ss2022 vlessenc reality" ./install.sh --configure
```

With `NEBULA_PROTOCOLS`, exactly those are on and every port and borrowed site
is kept. The control plane reads what each server serves at its usage poll and
offers a protocol that is new there within a minute. A protocol turned off on
a server is not withdrawn on the server's word yet: `--configure` prints the
command for the control plane.

### TCP speed on lossy lines (BBR)

`NEBULA_BBR` (`on`, the default, or `off`) sets the kernel's TCP congestion
control through `/etc/sysctl.d/98-nebula-bbr.conf`. `on` uses BBR with the
`fq` queue where the kernel offers it, and leaves an algorithm other than
`cubic` or `reno` chosen by hand alone. `off` goes back to `cubic`. Hysteria2
and WireGuard run over UDP and are not affected. The panel's protocol settings
of each server have it too.

### Post-quantum key exchange (TLS)

`NEBULA_TLS_PQ` (`auto`, the default, `on` or `off`) sets the key exchange
of every TLS site nginx serves, hand-made sites included, through one
http-level file, `/etc/nginx/conf.d/nebula-tls-groups.conf`:

- `auto`/`on`: `ssl_ecdh_curve X25519MLKEM768:X25519:prime256v1;` when
  `nginx -t` accepts it (OpenSSL 3.5 or later, as Ubuntu 26.04 ships).
  Otherwise X25519 and P-256; `on` then warns.
- `off`: X25519 and P-256, named explicitly, since OpenSSL 3.5's default
  already includes the hybrid group.

Older clients fall back to X25519. Check it from a machine with OpenSSL 3.5:

```bash
openssl s_client -connect vpn.example.org:443 -groups X25519MLKEM768 </dev/null 2>&1 | grep -i 'group'
```

It is also a setting on the panel's **Protocols** page.

### WireGuard preshared keys

Each WireGuard peer gets a random preshared key when an app that supports it
asks for a peer; the agent writes it into the server's config, and the
reconciliation run puts back one that is missing or different. Roll out in
this order: agents, then the API, then the apps. The API leaves the field out
for an agent that is not sent a key, so an older agent keeps working until an
updated app connects.

### Ubuntu 26.04

- AppArmor confines `wg` to `/etc/wireguard`: `install.sh` adds
  `/etc/apparmor.d/local/wg` so it can read the server key and the agent's
  configs. Without it `wg-quick@wg0` fails with `fopen: Permission denied`.
- The release upgrade replaces Python 3.12 with 3.14: run
  `install.sh --configure` afterwards, which builds the agent's environment
  again.

### From the admin panel

Server health, a server's **Protocols** (owners, with step-up): each protocol
on or off with its port, the WireGuard port and Hysteria2's hop range. The
server's agent leaves the change in `/var/lib/nebula/configure/request.json`;
`nebula-configure.path` starts `infrastructure/configure/apply-request.py`
(root), which checks it again and runs `install.sh --configure` with it, as
above. The page shows whether the change was made or why not (the
installer's `error:` line; the whole run is in `/var/log/nebula-configure.log`).
Within a minute of a finished change the control plane offers and withdraws
the protocols too, on every server (the usage poll acts on it, whether or not
the page is open).

Not changed there, by design:

- XHTTP's port: the installer writes nginx's site for it again on every run.
  Use `--configure` on the server.
- The first server's gRPC port, and that of an added server with a Cloudflare route: the CDN
  forwards to it.
- The port of a protocol a relay forwards: relays forward to the usual port.
  Hysteria2 is the exception, since 8450 always leads to it.
- Ports the server itself uses (SSH's, 22, 53, 80, 8444, 8446, 9443), TCP 443
  (nginx), any port something else already listens on, a port a relay on this
  server forwards, and UDP 8450 for Shadowsocks (it always leads to Hysteria2).

A joined server's page also has its **DNS upstreams**: where its resolver
(`nebula-dns`, infrastructure/adguard/README.md) asks, one per line, by IP
address (`https://1.1.1.1/dns-query`, `tcp://1.1.1.1:53`, `tls://9.9.9.9`).
The same request file carries them; root writes `NEBULA_DNS_UPSTREAMS` in
`/etc/nebula/dns.env` and restarts the resolver, putting the old line back if
it does not start. The installer keeps that line when run again. A server in
Iran needs `tcp://` upstreams: DNS over HTTPS and TLS to them is reset there
and plain UDP answers are forged. The first server's resolver is AdGuard Home
in the control plane's stack and is not changed there.
