# Nebula's own resolver (roadmap 26)

AdGuard Home answers the DNS of tunnelled Xray clients, so their lookups no
longer go to a public resolver chosen by the app. It filters nothing (the
ad-blocking profiles keep AdGuard's public filtering resolver, chosen by the
app), keeps no query log and no statistics, and asks its upstreams over
DNS-over-HTTPS, so the hosting network sees neither the names nor the
answers.

## Every server has one

`install.sh` sets it up on every server, since 2026-11-04:

- **Control plane:** AdGuard Home in the compose stack (`dns`), from
  `AdGuardHome.yaml` when the server has no config of its own yet.
- **Joined server (`--join`):** `dnsproxy` as `nebula-dns.service`, same
  address (127.0.0.1:5354), upstreams in `/etc/nebula/dns.env` (kept when
  present; the admin panel changes them on the server's Protocols page). No
  query log.
- Joined server, WireGuard: clients are told the tunnel's gateway
  (`NEBULA_WG_CLIENT_DNS`, kept when set); port 53 there is redirected to the
  resolver, which also listens on the gateway (`NEBULA_DNS_WG` in `dns.env`),
  and only `wg0` may reach it (marked `nebula-wg-dns` in `before.rules`).
- Both: the agent's `NEBULA_XRAY_DNS_REDIRECT` (kept when set) and the
  firewall exception below.

Upstreams are DNS over HTTPS **named by address** (`https://1.1.1.1/dns-query`
and others): finding an upstream by name takes a plain lookup first, and
inside Iran plain DNS is forged (from Tehran, `www.youtube.com` came back as
10.10.34.35). From Tehran only 1.1.1.1 answered over HTTPS on 2026-11-04;
`dnsproxy` asks all of them at once and takes the first answer.

The API hands out the address only for servers whose agent last reported its
resolver answering (the usage source `dns`); elsewhere `client_dns` is empty
and the app keeps its own resolvers. Before this, a joined server without a
resolver blackholed every lookup through it.

## How a lookup gets here

1. The API hands every Xray client `client_dns: ["198.18.0.53"]`
   (`NEBULA_XRAY_CLIENT_DNS`). That address is reserved (RFC 2544 benchmark
   range) and routes nowhere on the internet.
2. The app puts it in the tunnel's DNS settings; Android sends every app's
   lookups there, through the tunnel.
3. The agent renders one Xray rule ahead of the private-address block:
   `198.18.0.53` port 53 goes to a `freedom` outbound that redirects to
   `127.0.0.1:5354` (`NEBULA_XRAY_DNS_REDIRECT=198.18.0.53=127.0.0.1:5354`).
   Nothing else can use that outbound: it only ever dials the resolver.
4. Docker publishes the container's port 5353 on `127.0.0.1:5354`, loopback
   only.

Hysteria2 runs outside Xray. Its clients get the same `client_dns`; the
agent's Hysteria2 rules let `198.18.0.53` port 53 through, and `install.sh`
adds a kernel rule (marked `nebula-local-dns` in `before.rules`) that sends
this host's own connections to `198.18.0.53:53` to `127.0.0.1:5354`. Before
(2026-11-04) their lookups left the server in plain text, forged in Iran.

## Deploying

```sh
sudo install -d -m 700 /etc/nebula/adguard/conf /var/lib/nebula/adguard/work
sudo install -m 600 infrastructure/adguard/AdGuardHome.yaml /etc/nebula/adguard/conf/
# compose.env:  NEBULA_XRAY_CLIENT_DNS=198.18.0.53
# agent.env:    NEBULA_XRAY_DNS_REDIRECT=198.18.0.53=127.0.0.1:5354
docker compose -p nebula-production --env-file /etc/nebula/compose.env -f production.yaml up -d dns
docker compose -p nebula-production --env-file /etc/nebula/compose.env -f production.yaml up -d --force-recreate --no-deps api
sudo systemctl restart nebula-vpn-agent
```

### The host firewall

`/etc/ufw/before.rules` rejects every new connection the `nebula-xray`
user opens to this host or a local network (see deployment.md, "Host
firewall for the transports"). The resolver needs exactly one exception,
**above** those rejects:

```
-A ufw-before-output -m owner --uid-owner nebula-xray -d 127.0.0.1/32 -p udp --dport 5354 -j ACCEPT
-A ufw-before-output -m owner --uid-owner nebula-xray -d 127.0.0.1/32 -p tcp --dport 5354 -j ACCEPT
```

then `sudo ufw reload`. Without it the redirect is refused and every lookup
through the tunnel fails.

## The admin page

There is none to reach: the container's page is not published on the host,
and the configuration has no users. Settings are changed in
`AdGuardHome.yaml` and the container restarted.

## Checking it

```sh
dig @127.0.0.1 -p 5354 example.com +short          # answers
sudo -u nebula-xray dig @127.0.0.1 -p 5354 example.com +short   # answers (the exception)
docker logs nebula-production-dns-1 | tail          # no query lines
```

On a phone, Settings > Diagnostics > Leak test shows the resolver network
as Quad9 or Cloudflare (the upstreams), not the phone's ISP.
