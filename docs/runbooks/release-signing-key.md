# The release signing key

Android identifies an app by the key it was signed with, not by its package
name. If this key is lost, no further update can ever be installed over an
existing Nebula install: every user has to uninstall first, losing their local
state, and has to be persuaded to do so through a channel that is not the app.
There is no recovery, no appeal, and no reissue.

It is never committed, and it lives outside every copy of the repository.

## What has to be backed up

Both files, together. Either alone is useless.

They live outside every copy of the repository, in `~/.nebula-release/`
on the release machine (maintainers only), where the Android build looks for
them; `NEBULA_KEY_PROPERTIES` can name another `key.properties`.

| File | What it is |
|---|---|
| `~/.nebula-release/nebula-release.jks` | the key itself |
| `~/.nebula-release/key.properties` | the two passwords, the alias, and the keystore's absolute path |

## Identity of the current key

Recorded here so a restored copy can be checked before anyone trusts it. None
of this is secret — the certificate ships inside every APK.

```
Alias    nebula
Owner    CN=Nebula VPN, OU=Nebula, O=Nebula, L=Unknown, ST=Unknown, C=US
Valid    2026-09-01 to 2056-08-24
SHA-256  4F:14:93:A2:38:77:0C:59:F3:08:82:DB:4B:01:72:BE:
         DA:E7:2E:81:51:25:28:C5:8B:D9:BA:37:55:36:4A:59
```

Verify a restored keystore matches:

```
keytool -list -v -keystore nebula-release.jks -alias nebula
```

If the SHA-256 differs, it is a different key and will not update the installed
app.

## Backing it up

Keep encrypted copies in at least two places, one of them offline, and test
that they open. Never keep the plain keystore on a server: whoever takes the
server could sign an update for everyone who has the app.

After a restore, check the fingerprint against the one above before using it.

## The manifest signing key

A second, separate key signs each release's `SHA256SUMS.txt`, so a download
can be traced to whoever holds it rather than only matched against a list anyone could have rewritten. OpenSSH's own
file signing (`ssh-keygen -Y sign`, namespace `nebula-release`): nothing to
install on Windows 10+, Linux or macOS. Created 2026-10-14.

| File | Where | Committed |
|---|---|---|
| private key | `~/.nebula-release/nebula-release-sign` (no passphrase, like the release builds' other keys) | never -- outside the repository |
| public key | `docs/release-signers`, as OpenSSH's allowed-signers line | yes |

```
ED25519  SHA256:gu56x3w7gUsczR/KJx8GQKkEEavWUTNeCAeA6TVJZZc  Nebula VPN releases
```

Back it up the same way as the Android key.

## If it is already lost

Nothing here recovers it. The next release is signed with a new key, gets a
different package identity, and every existing install must be removed by hand
before the replacement will install. Say so plainly in the release notes rather
than letting people discover it as a failed update.
