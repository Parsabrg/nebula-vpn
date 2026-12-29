# Nebula VPN

Nebula VPN is an open-source VPN for filtered networks. The apps for Android, Windows and Linux cost nothing. To connect
you need a server: run your own, use one that somebody gives you access to, or try public servers in Free mode.

**[Download](https://github.com/Parsabrg/nebula-vpn/releases/latest)** · **[Install guide](https://parsabrg.github.io/nebula-vpn/install/)** · **[Run a server](https://parsabrg.github.io/nebula-vpn/server/)** ·
**[Help](https://parsabrg.github.io/nebula-vpn/help/)**

<p align="center">
  <a href="https://github.com/Parsabrg/nebula-vpn/releases/latest"><img src="site/img/app.webp" width="780" alt="The Nebula VPN app on Android: connected, the list of servers, and the protocols of a server"></a>
</p>

## Get started

1. **Download the app** from the [latest release](https://github.com/Parsabrg/nebula-vpn/releases/latest):

   | Your device | File |
   |---|---|
   | Android phone or tablet | `android-arm64.apk`, or `android-universal.apk` if you are not sure |
   | Windows 10 or 11 | `windows-x64-setup.exe`, or the portable `.zip` |
   | Linux | `linux-x64.deb`, `.AppImage` or `.tar.gz` |

2. **Open it and choose where to connect.** With a server, enter its address or open the link its administrator sent
   you. Without one, use *Free mode* with public servers or links of your own.
3. **Press Connect.** *Automatic* tests the server's protocols on your network and uses one that carries traffic.

On iPhone, iPad and Mac, a link from your server works in any Xray-compatible app: see the
[install guide](https://parsabrg.github.io/nebula-vpn/install/).

To run your own server, on a fresh VPS with Ubuntu 24.04 or Debian 12, as root:

```bash
git clone https://github.com/Parsabrg/nebula-vpn nebula && cd nebula && ./install.sh
```

More under [Install a server](#install-a-server).

## In pictures

<table>
  <tr>
    <td width="33%" valign="top"><img src="site/img/app-servers.webp" width="244" alt="Servers and relays"><br><b>Servers and relays</b><br>Pick a server or let Fastest choose. With a relay you enter in one country and leave in another. Cloudflare WARP works without a server.</td>
    <td width="33%" valign="top"><img src="site/img/app-protocols.webp" width="244" alt="Every protocol, tested"><br><b>Every protocol, tested</b><br>See the delay and speed of each one on your network, or leave it on Automatic.</td>
    <td width="33%" valign="top"><img src="site/img/app-dns-tunnel.webp" width="244" alt="DNS tunnel"><br><b>DNS tunnel</b><br>There are three engines. They are slow, so the app only uses one if you pick it.</td>
  </tr>
  <tr>
    <td width="33%" valign="top"><img src="site/img/app-choose-apps.webp" width="244" alt="Choose your apps"><br><b>Choose your apps</b><br>On Android, apps you tick skip the VPN and use your normal connection.</td>
    <td width="33%" valign="top"><img src="site/img/app-tests.webp" width="244" alt="Built-in tests"><br><b>Built-in tests</b><br>Measure your speed and lost packets, and see if anything leaks around the VPN.</td>
    <td width="33%" valign="top"><img src="site/img/app-looks.webp" width="244" alt="Your look"><br><b>Your look</b><br>Four designs, light and dark, and any accent colour.</td>
  </tr>
</table>

The servers and figures in the pictures are examples.

## What it does

- **Protocols:** VLESS over WebSocket, gRPC, XHTTP and raw TCP+TLS (Xray),
  Hysteria2, and WireGuard. *Automatic* tests them on your network and
  remembers which ones worked for each server.
- **Blocked addresses:** the app reaches its server directly or through
  Cloudflare with ECH. When one route stalls it tries the next, and it gets
  new routes from the server without an update. Connections can use a CDN if
  you set one up, and a scan finds a Cloudflare address that works well on
  your network.
- **Free mode:** without a server or an account, the app starts with the
  [free_sub](https://github.com/Parsabrg/free_sub) subscription (public
  configurations verified through Xray), plus any links and subscriptions the
  person adds (VLESS, REALITY, VMess, Trojan, Shadowsocks, Hysteria2).
- **Routing:** sanctioned services (sites that block your country) through the VPN
  and everything else direct, your own rules, local network direct.
  Changes apply while you are connected.
- **Protection:** kill switch on Windows and Linux, Android's always-on VPN,
  DNS through the VPN. The app keeps checking that the connection works. On
  Windows and Linux, if the program behind it stops, the app starts it again on
  the same server and protocol, three times at most.
- **Accounts:** people ask for an account, an administrator approves it, and
  they set a password from a link that works once. There is no public
  sign-up. Administrators can limit devices, set an end date and remove a
  device.
- **Admin panel:** users and requests, devices and their online status,
  server controls (active, maintenance, disabled), usage, and a security
  dashboard.
- **Operations:** encrypted nightly backups off the host with a tested
  restore, health and reachability timers with alerts, signed releases with
  an SBOM, an update check in the apps.
- **Languages:** English, Persian, Arabic, Turkish, Russian, Chinese,
  German, French, Spanish and Dutch.

## Design principles

- No unrestricted public registration.
- Client WireGuard private keys never leave the device.
- Xray credentials are unique per device and never exposed through logs,
  analytics or error reports. A subscription link (for iOS apps) exists only
  when the account holder makes one; it holds credentials of its own, counts
  as a device, and is revoked like one.
- No connection logs and no IP addresses kept; see the
  [privacy policy](docs/privacy.md) and the [terms of use](docs/terms.md),
  also in the app under Settings and on the
  [website](https://parsabrg.github.io/nebula-vpn/privacy.html).
- The public API never gets root or a shell. VPN changes go through narrow
  WireGuard, Xray and Hysteria2 drivers behind a mutually authenticated
  agent.
- Secrets live in files outside Git, never in the repository.

## Workspaces

```text
apps/
  admin/          Next.js administrator panel
  mobile/         Flutter app for Android, Windows and Linux
services/
  api/            FastAPI control plane (also the migrate, usage and prune jobs)
  worker/         Mail delivery from the API's outbox
  vpn-agent/      Root-side agent that drives WireGuard, Xray and Hysteria2
infrastructure/
  compose/        Development and production Compose files
  nginx/          Reverse proxy, TLS and the CDN route
  systemd/        Units and timers for the agent, Xray, Hysteria2, backups
  backup/         Backup and restore
  polkit/         What the agent may restart
docs/             Architecture, threat model, ADRs, runbooks
.github/          CI on GitHub-hosted runners, security scans, Dependabot
```

## Documents

[CHANGELOG.md](CHANGELOG.md) lists changes; [CONTRIBUTING.md](CONTRIBUTING.md) says how to send one;
[SECURITY.md](SECURITY.md) says how to report a vulnerability privately.

- [Architecture](docs/architecture.md) and [threat model](docs/threat-model.md)
- [Deployment](docs/runbooks/deployment.md) and
  [environment variables](docs/environment.md)
- [Client releases](docs/runbooks/client-release.md)
- [Monitoring](docs/runbooks/monitoring.md)
- [Development guide](docs/development.md): toolchain, quality gates and the
  loopback-only Compose stack

## Install a server

On a fresh VPS with Ubuntu 24.04 or Debian 12, or newer (2 GB of memory is enough), as root:

```bash
git clone https://github.com/Parsabrg/nebula-vpn nebula && cd nebula && sudo ./install.sh
```

It asks for a domain, the administrator's email, how to send email, and
finally the administrator's password. It does the rest itself in about 15
minutes: Docker, keys, the certificate, nginx, the firewall, Xray, Hysteria2,
WireGuard, the VPN agent and daily encrypted backups. Before it asks for the certificate it tells you the two DNS records
to create. Run it again to change the answers. It keeps what is
already set up. To update, `sudo ./install.sh --update` moves the checkout to
the newest release tag (never backwards, never over local changes), lists what
changed, and reruns from it; `--update v0.1.34` picks a release.
[CHANGELOG.md](CHANGELOG.md) says what each release changed.
To check that every protocol the server offers carries traffic, run
`sudo python3 infrastructure/check-protocols.py`: it connects through each one
the way the app does and fetches a page.

- **Server on a filtered network:** where PyPI's download host is unreachable,
  the installer notices and asks for an HTTP proxy for the build. Pick a domain
  that the network does not filter; some networks block DuckDNS, and its names
  then cannot get a certificate.
- **Backups:** kept encrypted in `/var/backups/nebula`. The installer shows
  the backup key once; keep it off the server. On a new server,
  `sudo ./install.sh --restore <backup file>` brings everything back: users,
  devices, keys and the server's identity. A lost or exposed key:
  `sudo ./install.sh --new-backup-key` makes a new one for backups from then on.
- **Protocols and ports:** `sudo ./install.sh --configure` turns protocols
  on or off (including Shadowsocks-2022, VLESS Encryption and VMess) and
  changes their ports; the firewall, nginx, WireGuard and the server's offer
  to apps follow. Nebula writes Xray's configuration itself, so editing it by
  hand is overwritten.
- **Admin panel from known addresses only:**
  `sudo NEBULA_ADMIN_ALLOW=203.0.113.7,198.51.100.0/24 ./install.sh` lets only
  those addresses open the panel and the admin API; everyone else gets 403.
  The app's API is not affected. The panel's Settings, Panel access, change
  the list later (owners; a list without the address asking is refused).
  `sudo NEBULA_ADMIN_ALLOW=any ./install.sh --configure` opens it again.
  Over the VPN is not an option: VPN clients are kept away from the server
  itself.
- **More servers:** the panel's Server health → **Add server** gives a
  one-line `install.sh --join` command for the new machine.
- **Apps:** in the app, "Connect to your server" takes the address the
  installer prints, or the pairing link from the admin panel.

## Local configuration

Copy `.env.example` only for local development and replace placeholders outside
Git. Production secrets are mounted as files. Do not commit `.env`, private
keys, certificates, WireGuard configurations, Xray profiles, subscription
links or database backups.

## License

Nebula VPN is free software, licensed under the GNU General Public License,
version 3 or (at your option) any later version: see [LICENSE](LICENSE).
The third-party software it ships or builds on, and their licenses, are
listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md); the app shows
them under Settings > Open-source licenses.
