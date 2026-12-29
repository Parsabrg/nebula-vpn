# Mail authentication

People get their activation code and password resets by email. If that email
lands in spam, they cannot get into their account, so the sending domain needs
SPF, DKIM and DMARC records.

The examples use Resend and `example.org`. Your provider shows its own values.

## The records

| Mechanism | Where | Example |
|---|---|---|
| SPF | `send.example.org` TXT | `v=spf1 include:amazonses.com ~all` |
| DKIM | `resend._domainkey.example.org` TXT | the key your provider gives you |
| DMARC | `_dmarc.example.org` TXT | `v=DMARC1; p=none` |

SPF sits on `send.` because Resend uses that name as the envelope (return-path)
domain. DMARC is checked against the **From** domain, `example.org`, so its
record belongs there.

## Why DMARC matters

Gmail has required DMARC from bulk senders since February 2024, and a missing
record counts against everyone else too. Without it, more of your email ends up
in spam.

## The record to publish

In Cloudflare, on zone `example.org`:

```
Type     TXT
Name     _dmarc
Content  v=DMARC1; p=none; rua=mailto:<address>
Proxy    DNS only (TXT records are never proxied)
```

`p=none` publishes a policy and asks for reports without changing how any
receiver treats the mail. Start there, and use the reports to confirm that
your mail aligns before you tighten the policy.

On `rua`: an address **on this domain** needs no further setup. An address on
any other domain (a personal Gmail, say) requires an authorising record at that
domain, which is not worth the trouble. Omit `rua` entirely if there is nowhere
to receive reports. The policy is still valid and still helps delivery.

## Alignment, before tightening the policy

DMARC passes if **either** SPF or DKIM aligns with the From domain.

- **DKIM aligns exactly.** The key is published at
  `resend._domainkey.example.org`, so it signs as the same domain the mail
  claims to be from. This leg passes under both relaxed and strict alignment.
- **SPF aligns loosely.** The envelope domain is `send.example.org`, a
  subdomain of the From domain. That passes relaxed alignment, which is DMARC's
  default, and would fail under `aspf=s`.

So do not set `aspf=s` without moving SPF, and do not go to `p=quarantine` or
`p=reject` until reports confirm real mail is passing. Otherwise password resets
can stop arriving.

## Checking it took effect

```
nslookup -type=TXT _dmarc.example.org 8.8.8.8
```

## What "delivered" means in the panel

`email_deliveries` records what the Resend API accepted, not what reached an
inbox. A row marked delivered is consistent with the message sitting in a spam
folder, or being dropped after acceptance. If someone says a code did not
arrive, a "delivered" row does not prove otherwise.
