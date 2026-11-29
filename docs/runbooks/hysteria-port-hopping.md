# Hysteria2 port hopping

With hopping, the server answers Hysteria2 on a UDP range as well as on its
own port, and the app moves between the range's ports every 30 seconds. A
block on one port then does not end the connection.

- **New installs** hop on `20000-50000/udp`: `install.sh` writes
  `NEBULA_XRAY_HYSTERIA_HOP_PORTS=20000-50000` to `/etc/nebula/agent.env` and
  adds a redirect from the range to the Hysteria2 port in
  `/etc/ufw/before.rules` (marked `nebula-hysteria-hop`).
- **Existing servers** do not change by themselves. The redirect opens no
  other port: the firewall sees each packet on the Hysteria2 port, which is
  already open.

## Turning it on for an existing server

This changes what the server listens on, so the operator decides.

```sh
sudo NEBULA_XRAY_HYSTERIA_HOP_PORTS=20000-50000 ./install.sh
sudo iptables -t nat -S PREROUTING | grep 20000:50000
```

`install.sh` saves the range in `agent.env`, writes the redirect and
restarts the agent. Apps learn the range with their next Hysteria2
credential (a reconnect).

## Turning it off

```sh
sudo NEBULA_XRAY_HYSTERIA_HOP_PORTS= ./install.sh
```

## Limits

- IPv4 only.
- The redirect is written for the Hysteria2 port at the start of each run. If
  the port is moved with `--configure`, run `sudo ./install.sh` once more.
- A Cloudflare route is TCP; hopping applies only to the direct UDP route.
