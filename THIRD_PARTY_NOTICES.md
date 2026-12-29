# Third-party software in Nebula VPN

Nebula VPN is licensed under the GNU General Public License, version 3 or any
later version (`GPL-3.0-or-later`, see [LICENSE](LICENSE)). It ships, or
builds against, the software below. Each keeps its own license; every one is
compatible with distributing Nebula under the GPL. This file is the license
audit.
Re-check it when a dependency or a bundled binary changes.

Audited 2026-10-17 against `apps/mobile/pubspec.lock`, the three services'
locked environments, `apps/admin/package-lock.json` (production packages)
and the vendoring scripts that fetch the engines.

## Bundled engines and native libraries

These ship as separate programs or libraries beside the app. Where one is not
linked into Nebula's own code, the GPL treats the combination as an
aggregate and each keeps its own terms.

| Component | Where | License | Notes |
|---|---|---|---|
| Xray-core | Windows, Linux (`xray`) | MPL-2.0 | XTLS/Xray-core. MPL-2.0 is compatible with GPL-3.0. |
| AndroidLibXrayLite (`libv2ray.aar`, `libgojni.so`) | Android | LGPL-3.0 | 2dust/AndroidLibXrayLite; Xray-core underneath. |
| Hysteria | all (`hysteria`, `libhysteria.so`) | MIT | apernet/hysteria |
| CottenDNS client (DNS tunnel, plan 10) | Android (`libcottendns_client.so`), with its Iran resolver list | MIT, bundling quic-go (MIT), QPACK (MIT) and SOAR (Apache-2.0); all four notices in `cottendns.txt` | WhiteDNS/CottenDNS |
| StormDNS client (DNS tunnel engine) | Android (`libstormdns_client.so`), Windows (`stormdns_client.exe`), Linux (`stormdns_client`) | MIT, bundling BurntSushi/toml (MIT), klauspost/compress, pierrec/lz4 and golang.org/x (BSD-3-Clause); all notices in `stormdns.txt` | NullRoute1970/StormDNS, release archives pinned by digest in `vendor_plugin.py` and the desktop vendor scripts |
| Soar (DNS tunnel engine) | Android (`libnebula_soar.so`), Windows (`nebula_soar.exe`), Linux (`nebula_soar`) | Apache-2.0, with golang.org/x/crypto (BSD-3-Clause); notices in `soar.txt` | getlantern/soar v0.2.6 as a library inside Nebula's own bridge (`github.com/Parsabrg/soar-bridge`, GPL-3.0), built by the `soar-bridge` workflow and pinned by digest |
| Aether (Cloudflare WARP client) | Android (`libaether.so`), Windows (`aether.exe`), Linux (`aether`, the static musl build) | AGPL-3.0, its bundled crates' notices in `aether-third-party.txt` | Aether 2.5.4 with a username and password on its local proxy, built from the public fork Parsabrg/Aether (tag v2.5.4-nebula.1; upstream patterniha/Aether). The release binaries are pinned by digest in `vendor_plugin.py` and the desktop vendor scripts, and run as a separate program. AGPL-3.0 and GPL-3.0 may be combined (GPL-3.0 section 13); its source is the tagged fork. |
| Psiphon tunnel core ("Leave outside Iran") | Android (`libpsiphon.so`), Windows (`psiphon-tunnel-core.exe`), Linux (`psiphon-tunnel-core`) | GPL-3.0, the Go modules' notices of all three builds in `psiphon-third-party.txt` | CluvexStudio/psiphon-tunnel-core (a fork of Psiphon-Labs/psiphon-tunnel-core) at commit 83aa73b9b982e7421e00117f5b0c5aceb5dda452, as built and shipped inside the Aether v2.5.4-nebula.1 release archives (same digests); started by Aether as a separate program |
| TLS fingerprint presets (`warp_settings.dart`) | all | GPL-3.0 | Ported from patterniha/PattNG's `AetherFingerprint`. |
| hev-socks5-tunnel (`libhev-socks5-tunnel.so`) | Android | MIT | heiher/hev-socks5-tunnel, built from source by `vendor_plugin.py` |
| WireGuard for Android (`libwg-go.so`, `libwg.so`, `libwg-quick.so`) | Android | Apache-2.0 (tunnel library), MIT (wireguard-go) | WireGuard/wireguard-android |
| Wintun (`wintun.dll`) | Windows | WireGuard LLC "Prebuilt Binaries License" | Redistributed unmodified, as that license allows; loaded by Xray, not linked into Nebula. Its terms ship beside it as `LICENSE-wintun.txt`. |
| GeoIP database (`geoip.dat`) | Windows, Linux | CC-BY-SA-4.0 | v2fly/geoip, via the Xray release. Attribution: v2fly contributors. CC-BY-SA-4.0 is one-way compatible with GPL-3.0. |
| Domain lists (`geosite.dat`) | Windows, Linux | MIT | v2fly/domain-list-community, via the Xray release. |
| Iran routing data (`geoip:ir`, `geosite:category-ir` in `geoip.dat` and `geosite.dat`) | all | GPL-3.0 | Chocolate4U/Iran-v2ray-rules; the two entries cut from a release by `tool/trim_geodata.py --update-iran` into `apps/mobile/tool/iran_rules` (release named in `RELEASE`), in place of v2fly's. |
| CameraX (`libimage_processing_util_jni.so`, `libsurface_util_jni.so`) | Android | Apache-2.0 | AndroidX camera libraries, used by the QR scanner. |
| Flutter engine and Dart runtime | all | BSD-3-Clause | |

## The app's Dart packages

105 packages from `pubspec.lock` (direct and transitive), read from each
package's LICENSE file:

| License | Packages |
|---|---|
| BSD-3-Clause | 84 (including the Flutter SDK packages, `camera`, `zxing2`, `flutter_secure_storage`, `go_router`, `intl`, `shared_preferences`) |
| MIT | 15 (including `dio`, `flutter_riverpod`, `tray_manager`, `window_manager`) |
| Apache-2.0 | 4 (including `cryptography`) |

Two are vendored and patched in this repository:
`flutter_v2ray_client` (MIT, Amir Ziari) and `flutter_secure_storage_windows`
(BSD-3-Clause, German Saprykin). Their license files are kept with them.

**Removed for this audit:** `mobile_scanner`. Its Android build bundled
Google's closed ML Kit barcode library, with parts of Play Services and
Firebase -- not compatible with shipping Nebula under the GPL, and not a fit
for a privacy tool. The QR scanner now decodes with ZXing (`zxing2`,
BSD-3-Clause) from `camera` frames, and the app no longer carries any Google
proprietary component.

## Server side

| Part | Packages | Licenses |
|---|---|---|
| API, agent, worker (Python) | 81 | MIT, BSD, Apache-2.0, ISC, PSF and MPL-2.0; `psycopg` and `psycopg-binary` are LGPL-3.0-only |
| Admin panel (npm, production) | 53 | MIT, Apache-2.0, ISC, BSD-3-Clause, 0BSD; `sharp`'s `libvips` binaries are LGPL-3.0-or-later; `caniuse-lite` data is CC-BY-4.0 |
| Admin panel fonts (served from `apps/admin/public/fonts`) | Geist, Geist Mono, Material Icons Outlined | Geist: SIL OFL 1.1 (`OFL.txt` beside them); Material Icons: Apache-2.0 (Google) |
| AdGuard Home (self-hosted resolver image) | 1 | GPL-3.0 |
| CottenDNS server (DNS tunnel, plan 10; github.com/WhiteDNS/CottenDNS, released binary) | 1, bundling quic-go, QPACK and SOAR | CottenDNS: MIT (Amin Mahmoudi, NullRoute1970, tajirax; MasterDnsVPN -> StormDNS -> CottenDNS); quic-go: MIT; QPACK: MIT; SOAR: Apache-2.0. The licence files ship with the binary in `/usr/local/share/doc/nebula-cottendns/` |
| StormDNS server (DNS tunnel engine; github.com/NullRoute1970/StormDNS, released binary) | 1 | MIT; bundles BurntSushi/toml (MIT), klauspost/compress, pierrec/lz4 and golang.org/x (BSD-3-Clause). Downloaded from upstream's release by `install.sh`, pinned by digest |
| Soar bridge (`github.com/Parsabrg/soar-bridge`, Nebula's own code) | 1 | GPL-3.0 (Nebula), using getlantern/soar (Apache-2.0) and golang.org/x/crypto (BSD-3-Clause); `LICENSE-soar` ships in the release beside the binaries |
| CottenRouter (DNS router on port 53; github.com/TaJirax/CottenRouter, released binary) | 1 | MIT. Downloaded from upstream's release by `install.sh`, pinned by digest |

LGPL-3.0 and CC-BY-4.0 are compatible with GPL-3.0; CC-BY-4.0 needs the
attribution kept, which `caniuse-lite` carries in its own package.

## Where a person finds this in the app

The app's licenses page (Settings › Open-source licenses) lists every Dart
package's license, collected by Flutter at build time, and the bundled
engines above.
