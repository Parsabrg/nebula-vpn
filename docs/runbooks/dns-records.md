# DNS records

A deployment uses several names: the panel and the API, each server's own
name, the CDN names (proxied), each DNS tunnel's delegation and, when it
sends mail, its mail domain's DMARC policy. The admin
panel lists them all in one place: **Server health → DNS records**. Each one
is looked up live and shows whether the public DNS has it right. The same
list is available on the control plane:

```sh
docker exec nebula-production-api-1 nebula-api dns-records
```

It exits 1 when any record is missing or wrong.

## Making them by hand

Without a DNS provider token, use **Copy records to fix** and add each record
at your DNS provider. Each record says whether it is proxied: CDN names are
proxied, and every other record is "DNS only". Then use **Check again**.
Changes can take a few minutes to show up.

## Letting the control plane make them (Cloudflare)

1. In Cloudflare, go to **My Profile → API Tokens → Create Token**, limited to
   the zones your names live in, with only:
   - **Zone → Zone → Read** and **Zone → DNS → Edit** (the records);
   - **Zone → Origin Rules → Edit**, **Zone → Config Rules → Edit** and
     **Zone → Zone Settings → Edit** (the CDN route, below).
2. Save it in the admin panel (**Server health → DNS records → Cloudflare
   token**, owners only). It is tried at Cloudflare first, which lists the
   domains it can manage, then stored encrypted; **Use the installer's token**
   deletes it again. Or give it to the installer:

   ```sh
   sudo NEBULA_CLOUDFLARE_DNS_TOKEN=<token> ./install.sh
   ```

   The installer's is stored in `/etc/nebula/secrets/cloudflare_dns_token`, so
   later runs keep it; to remove it, empty that file. One saved in the panel
   is used instead of it. The token is read every time it is needed, so a new
   one works without a restart.

With a token, these all create or correct the records that need fixing:

- **Fix them at Cloudflare** on the DNS records page (this asks for a fresh
  sign-in code);
- `nebula-api dns-records --apply`;
- the first server's install, before it asks for the records.
- a joined server's install, for its own name (see below).

The same three also set up each CDN name's route at Cloudflare, which the
public DNS cannot show: an Origin Rule sending it to the server's port
(`NEBULA_CDN_ORIGIN_PORT`, 8445), one sending gRPC to its own inbound
(`NEBULA_CDN_GRPC_PORT`, 8447; told apart by its content type), a
Configuration Rule checking the server's certificate (SSL Strict), and
WebSocket on for the zone. The certificate's own check
(`/.well-known/acme-challenge/`) is left out of those rules and goes to port
80 in plain HTTP, so it passes before the certificate covers the name.
Rules of your own are never changed; one already doing the same is left
alone. **Network → gRPC** is the one step left to the dashboard: Cloudflare
has no API for it.

With a token, a first install also makes the CDN route itself:
`cdn-vpn.example.org` for `vpn.example.org` (one level under the zone:
Cloudflare's free certificate covers no deeper), on the certificate and in nginx, listed in the API's CDN
names and the routes apps learn (`NEBULA_CDN_NAME` names another, or `off`).

An added server gets a name of its own, `cdn-<its code>.example.org`, when it
joins, or from **Servers → Protocols → Cloudflare route** if it is there
already. The control plane makes the proxied record to that server's address
and one set of rules that all added servers share, then asks the server to put
the name on its certificate and in nginx. Apps get the route only after the
server has answered through it. Turning it off there takes it from the apps;
leave the record, or the server's certificate cannot be renewed.

A DMARC record (`v=DMARC1; p=none`) is added when mail is sent and the mail
domain has none; an existing policy is never replaced.

Each change goes in the audit log under the server it belongs to. Only the
records in the list are touched: existing records with other names stay as
they are. A record that Cloudflare refuses is shown with Cloudflare's reason,
and the other records still go ahead.

## Joined servers

With a token, **Add server** names the new server `<name>.<the API's
parent domain>` (with `api.vpn.example.org`, `amsterdam-1` becomes
`amsterdam-1.vpn.example.org`). The command it gives sets `NEBULA_DOMAIN`
to that name. Before the new server asks for its record, its install asks
the control plane to make it, using the join token:

- Only that name, and only pointing at the address the request comes from.
  An install that goes through `NEBULA_INSTALL_PROXY` gets the proxy's
  address, so it is refused and the record is made by hand.
- Never a name another server has.
- A new server never repoints an existing record. A rebuilt server may move
  its own name to its new address.

The token is not used up by this; enrollment uses it up later. Each record
made this way is written to the API's log.

A DNS tunnel needs its NS record in the parent zone, and its nameserver name
(`ns-<name>`) must sit beside the delegated name, not inside it. Both are in
the list.
