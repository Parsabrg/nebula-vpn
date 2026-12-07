# ADR 0005: Error reporting for the API and the apps

- Status: proposed (2026-12-07), for the operator to decide. Nothing is built.
- Date: 2026-12-07

## Context

The production audit of 2026-12-07 found no error reporting: an exception in
the API is a line in a container log nobody watches, and an app failure is
known only when someone copies the diagnostics report ("Copy report") and
sends it. The subscription-link timeout traced that day was hard to follow
because neither side recorded it.

The constraints are the project's own:

- `docs/privacy.md` promises the apps carry "no analytics, no crash
  reporting, no advertising, no third-party SDKs". Any app-side reporting
  changes that promise, so it must be opt-in, named in the privacy policy,
  and sent only to the deployment's own API.
- `docs/threat-model.md` requires that tokens, keys and request bodies never
  reach logs or error reports, and that logs never become a record of who
  used the service when. Subscription links, device tokens and Xray UUIDs
  are all bearer secrets.
- Nothing leaves the deployment: no hosted SaaS, including hosted Sentry.
- The control-plane host has 3.7 GB of RAM, no swap and 2 cores, and shares
  them with PostgreSQL, Redis, the API, the panel, Xray and a CI runner.
- Many users reach the API from Iran, through the CDN or a relay. App reports
  must ride the same routes as every other API call.

## Options

### A. Sentry, self-hosted

The reference tool, with the best grouping, release tracking and SDKs
(`sentry-sdk` for FastAPI, `sentry_flutter` for the apps).

- Resources: the official minimum is 4 cores, 16 GB RAM and 20 GB disk
  (Kafka, ClickHouse, Snuba, Relay, Symbolicator and more, a few dozen
  containers). Four times this host's memory: it needs its own server.
- Privacy: the SDKs send IP addresses, breadcrumbs (including HTTP URLs, which
  here contain secrets), local variables and request data unless each is
  turned off; `before_send` hooks can scrub, and server-side data scrubbing
  is on by default. Every one of those settings is a place to get it wrong.
- `sentry_flutter` adds a third-party SDK to the apps, against the privacy
  promise as written.
- Upkeep: frequent releases, a large upgrade path, its own backups.

### B. GlitchTip, self-hosted

An open-source server that accepts the Sentry SDKs' protocol: Django,
PostgreSQL, Redis and a worker, a handful of containers.

- Resources: about 512 MB minimum, 1-2 GB recommended (third-party
  deployment guides; GlitchTip's own figures were not checked). It could
  share the existing PostgreSQL and Redis, or run on a joined server.
- Privacy: the same SDKs, so the same defaults and the same scrubbing work as
  A; how much server-side scrubbing it adds was not checked.
- Less: no performance tracing worth the name, simpler grouping, fewer
  integrations. For a small deployment that is enough.
- Upkeep: a Compose service, a database to back up, an admin login to secure.

### C. No new service: structured error records in the API

The API already has PostgreSQL, an alert mail path (the first server's
health check mails what `server_problems.py` collects, to the address in
`alert_settings.py`) and the admin panel. Add:

1. In the API, one exception handler that writes an `error_events` row: time,
   route template (`/v1/sub/{secret}`, never the URL), exception type, a
   stack fingerprint, release, and a count per fingerprint per hour. No
   request bodies, headers, query strings, IP addresses or user IDs.
2. An opt-in setting in the apps ("Send error reports to this server", off by
   default) that posts the existing diagnostics report's error lines, with its
   existing redaction, to a new `POST /v1/client-errors`, rate-limited per
   device like every other route, through the same routes the app already
   uses.
3. A panel page listing fingerprints by count and last seen, and the existing
   alert mail for a new fingerprint or a spike.

- Resources: a table and an endpoint. Nothing new to run or back up.
- Privacy: fields are allowlisted by construction rather than scrubbed after
  the fact; the apps gain no SDK. The privacy policy gains one opt-in line.
- Less: no source maps or symbolication, no rich UI, grouping is ours to get
  right. Native crashes (Xray, the VPN service) are out of reach unless the
  app catches them.
- Upkeep: code the project owns and tests like the rest.

## Comparison

| | A. Sentry | B. GlitchTip | C. In the API |
| --- | --- | --- | --- |
| Fits the current host | No (16 GB) | Yes, tightly | Yes |
| Third-party SDK in the apps | Yes | Yes | No |
| Secrets kept out by | Scrubbing | Scrubbing | Allowlist |
| New things to run and back up | Dozens of containers | A few containers | None |
| Grouping, UI, symbolication | Best | Good | Basic |
| Reaches users in Iran | Needs a route of its own | Needs a route of its own | Existing routes |

## Recommendation

C. It keeps the apps' "no third-party SDKs" promise, adds nothing to run on a
host already short of memory, and puts redaction in the schema rather than in
configuration. Its ceiling is grouping and native crashes; if those start to
matter, B can be added later behind the same `POST /v1/client-errors` (the
API forwarding scrubbed events), without shipping an SDK in the apps.

## Decision needed

1. Which option (A, B, C, or none for now).
2. For any app-side reporting: opt-in (recommended) or on by default, and the
   privacy-policy wording.
3. Retention for error records (recommended: 30 days, like off-site backups).

## Sources

- Sentry self-hosted requirements: https://docs.sentry.io/server/installation/docker
- GlitchTip resource figures (third-party):
  https://www.ssdnodes.com/learn/self-hosted-error-tracking-sentry-alternatives
