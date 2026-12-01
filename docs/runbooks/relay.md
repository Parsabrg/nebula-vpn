# Relays

A relay is a joined server that forwards some of its ports to another server
(the exit), for networks that reach the relay and not the exit. The app lists
it as a server of its own, for example "Germany via Tehran". Traffic stays
encrypted from the phone to the exit; the relay only forwards packets (the
kernel does it, with no VPN software in the path) and never logs them.

- **One credential.** A device asking for the relay gets its credential on
  the exit, the same one the exit's own entry hands out, with the relay's
  address and port. Device limits, usage and revocation are the exit's.
- **What is offered.** Only the exit's profiles listed in `NEBULA_RELAYS`
  (and their ad-block siblings). WireGuard is never offered through a relay.
- **Health.** The relay's agent checks, with every usage poll, that the
  exit's forwarded TCP ports answer from the relay. While none does, or the
  relay's agent does not answer, the relay is listed as under maintenance and
  refuses connections (HTTP 423), instead of failing without a reason.
- **TLS** still names the exit (its certificate), so protocols with TLS show
  the exit's domain to filtering on the phone-to-relay leg too. Shadowsocks-2022
  and VLESS Encryption carry no domain.
- **Address.** Every relay user reaches the exit as the relay's one address.
  Nothing on the exit may limit or ban by address on the forwarded ports:
  fail2ban stays SSH-only, and the Xray site (8445) has no `limit_req`.

Turning a server into a relay changes what it runs and opens ports on it, so
it needs the operator's OK; the operator chooses the ports.

## From the admin panel

**Server health > Relays** lists every relay (those below in `NEBULA_RELAYS`
and those added there) and whether it is up. **Add relay** takes a name, the
exit, the relay's server (it must have joined first, from Add server), the
address people dial, and the relay's port for each protocol to offer; each
port starts as the protocol's own on the exit. Nothing has to be run on the
relay's server:

1. The control plane asks the relay server's agent, over its mutual-TLS
   link, to forward those ports to the exit's IPv4 address and to report in
   (`POST /v1/relay`). The agent is unprivileged and only writes the request
   to `/var/lib/nebula/relay/relay.env`.
2. `nebula-relay-apply.path`, a root unit `install.sh` installs, sees the
   file change and runs `infrastructure/relay/relay-apply.sh` on it: every
   value is checked again (an IPv4 exit, `here/proto:there` ports, never the
   exit's 22, 80, 8444 or 9443, never this server's SSH or a port in use),
   copied to `/etc/nebula/relay.env`, and applied as below.
3. The relay starts reporting within 30 seconds and is up in the app.

From abroad into Iran the first step often fails: TLS to Iranian servers is
filtered at times, and the agent cannot be reached. The relay's 30-second
check-in (`infrastructure/relay/relay-report.sh`) goes outward through the
CDN instead, and the control plane answers it with what the relay should be;
the relay saves that when it changed, and step 2 applies it. A relay that is
reporting in therefore follows the panel within a minute either way. Its very
first setup still needs the agent reached once, or the manual commands. The
reconcile sweep tells every relay server again every 15 minutes
(`nebula-api push-relays`), so a relay server reinstalled from scratch gets
its relays back without anyone adding them again; an unchanged relay is left
as it is.

A server can carry several panel relays, one per exit ("Germany via Tehran",
"Netherlands via Tehran"), each on its own ports: Add refuses a port another
relay on the same server already uses. In `relay.env` the first relay's exit
is `NEBULA_RELAY_TARGET`; a port for another exit names it
(`2083/tcp:203.0.113.9:8448`). The server reports in once for all of them.
**Remove** takes one relay's ports away; with none left its agent forwards
nothing, which takes the forwarding and the report timer down. When the agent cannot be reached, the relay is still saved and
the panel shows the commands to set the server up by hand (below). A server
installed before this needs `install.sh` run once more for the root unit.
A relay in `NEBULA_RELAYS` is changed in that file.

### REALITY through a relay

A panel relay does not carry REALITY (Vision and XHTTP) unless **Carry
REALITY too** is pressed for it, which asks first. A REALITY port answers
anyone: a connection without a valid key is passed on to the decoy site, and
through a relay that traffic crosses the relay server both ways. Scanners
find such ports within minutes; one relay measured about 19 GB a day of it
even with the exit's fallback limit. Turn it on only where the relay
server's traffic is unmetered or large, and watch Server health. **Stop
carrying REALITY** takes its ports away at once; on gives them at the next
usage poll. REALITY still works on the exit itself either way.

## On the relay

Write `/etc/nebula/relay.env`, then rerun the installer:

```sh
sudo tee /etc/nebula/relay.env <<'EOF'
NEBULA_RELAY_TARGET=<exit's IPv4 address>
# port here/proto:port on the exit
NEBULA_RELAY_PORTS=443/tcp:8453 443/udp:8450 8443/tcp:8451 8443/udp:8451 2053/tcp:8449 2083/tcp:8448 2087/tcp:8447 2096/tcp:8445
# connections the kernel can track at once (default 131072, about 40 MB)
NEBULA_RELAY_CONNTRACK_MAX=131072
EOF
sudo ./install.sh
```

`install.sh` then:

- forwards each listed port to the exit (DNAT) and rewrites the source to the
  relay (MASQUERADE), in a marked block of `/etc/ufw/before.rules`;
- lets the firewall forward only those ports, only to the exit;
- sizes connection tracking, and lets idle established connections go after
  two hours instead of five days (`/etc/sysctl.d/99-nebula-relay.conf`);
- sets `NEBULA_RELAY_CHECK_TARGETS` in `agent.env` for the health check.

It refuses the exit's SSH, port 80, panel (8444) and agent (9443), the relay's
own SSH and port 80, and any port already in use on the relay. Forwarding
stays IPv4 only.

A phone uses about one tracked connection per tunnel (XHTTP a few), so the
default fits thousands of users.

Turning it off: delete `/etc/nebula/relay.env` and rerun `sudo ./install.sh`.

## A relay that is not an exit

Set the relay's server to **Disabled** in Server health: it leaves the app's
server list and takes no connections of its own, while the usage poll still
asks it for its relay check (nothing else), so the relay stays up. Server
health shows it as "Disabled (relay only)". Its own Xray, Hysteria2 and
WireGuard keep running until they are stopped on the server.

## On the control plane

Add the relay to `/etc/nebula/compose.env` (one line of JSON), then restart
`api` and `usage`:

```sh
NEBULA_RELAYS=[{"code":"study-lab-1-via-tehran","display_name":"Germany via Tehran","exit":"study-lab-1","via":"tehran","host":"<relay's address>","ports":{"hysteria2":443,"vless-tcp-tls":2053,"vless-enc":443,"vless-grpc-tls":2087,"vless-xhttp-tls":2096}}]
```

`exit` and `via` are server codes; `ports` gives the relay's port for each of
the exit's profiles, matching `NEBULA_RELAY_PORTS` above. The app lists them in
this order, so put the fastest through the relay first; leave out any that
are too slow there (on the first relay, WebSocket and Shadowsocks-2022 ran
at 2-5 KB/s) and they are not offered, even if still forwarded. The relay is offered
to every account that may use the exit.

## First use and the API

An app that never used the relay has no credential for it and must reach the
API first. Test that with the exit's address blocked and the Cloudflare route
stalled. If it fails: the exit's Xray site (8445) also serves the API's
`/v1/`, so with 8445 forwarded the API is reachable through the relay under a
name the exit's certificate covers. Add a name such as `relay.<domain>`
pointing at the relay to the exit's certificate and to its Xray site's
`server_name`, and put `https://relay.<domain>:<relay port>` in
`NEBULA_API_ROUTES`. Never forward the relay's own port 80: its certificate
renews there.

## Traffic

Relayed traffic crosses the relay twice: in from the phone and out to the
exit, then back. A relay carrying X GB of users' traffic moves about 2X GB,
X of it international. Check the relay's plan for limits on international
traffic before turning it on; one server inside Iran sending a lot to one
foreign address is also easy for its provider to notice.

## Checking

```sh
sudo iptables -t nat -S PREROUTING | grep nebula-relay
sudo iptables -S ufw-before-forward | grep nebula-relay
docker exec nebula-production-usage-1 nebula-api collect-usage   # on the control plane
```

The relay's source `relay` must not be among the failed sources. On a phone,
pick the relay and test each protocol.

## The relay reports in

The exit's control plane also learns that a relay is up from the relay
itself: its server posts to the exit's API every 30 seconds, and a report
keeps the relay listed for 90. This is the direction the relay's traffic
takes, so it keeps working when TLS *into* the relay's country is filtered:
on 2026-11-11 Iran blocked TLS from abroad into the Tehran server from 16:00
UTC, the control plane's poll of the relay's agent failed, and "Germany via
Tehran" read Under maintenance while it carried traffic.

Nothing to set up. `install.sh` gives the control plane a random token
(`NEBULA_RELAY_REPORT_TOKEN` in `/etc/nebula/compose.env`, made once and kept
on later runs). When the control plane sets a relay up, it hands the relay's
agent the token and the address to report to, and the relay's
`relay-apply.sh` starts a timer that reports every 30 seconds. A control
plane installed before the token existed gets it on its next `install.sh`
run, and every relay gets it at the next sweep.

A wrong token or relay code gets 404 and records nothing.

## Ports

Leave the ports empty when adding a relay in the panel: at the next usage poll
every protocol the exit offers gets a free port on the relay's server --
never one something listens on there (its agent reports them), another
relay's, or inside Hysteria2's hopping range. When the exit later gains a
protocol, its relays get a port for it the same way. A port typed in the
panel is used as given.
