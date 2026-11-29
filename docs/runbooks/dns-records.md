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

Each change goes in the audit log under the server it belongs to. Only the
records in the list are touched: existing records with other names stay as
they are. A record that Cloudflare refuses is shown with Cloudflare's reason,
and the other records still go ahead.

A DNS tunnel needs its NS record in the parent zone, and its nameserver name
(`ns-<name>`) must sit beside the delegated name, not inside it. Both are in
the list.
