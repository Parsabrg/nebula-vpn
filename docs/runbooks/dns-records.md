# DNS records

A deployment uses several names: the panel and the API, each server's own
name, the CDN names (proxied) and each DNS tunnel's delegation. The admin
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

1. In Cloudflare, go to **My Profile → API Tokens → Create Token**. Grant only
   **Zone → Zone → Read** and **Zone → DNS → Edit**, limited to the zones your
   names live in.
2. Give the token to the installer once:

   ```sh
   sudo NEBULA_CLOUDFLARE_DNS_TOKEN=<token> ./install.sh
   ```

   The token is stored in `/etc/nebula/secrets/cloudflare_dns_token`, so later
   runs keep it. To remove it, empty that file. The token is read every time
   it is needed, so a new token works without a restart.

With a token, these all create or correct the records that need fixing:

- **Fix them at Cloudflare** on the DNS records page (this asks for a fresh
  sign-in code);
- `nebula-api dns-records --apply`;
- the first server's install, before it asks for the records.
- a joined server's install, for its own name (see below).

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
