#!/usr/bin/env bash
# Fetches the engines the Linux build bundles, from their official releases,
# each checked against a pinned SHA-256: the same versions the Windows build
# ships (tool/vendor_windows_runtime.ps1), except Xray. A mismatch stops the
# build.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
destination="$root/assets/linux_runtime"
# Xray v26.11.9 plus the decoy hello (sockopt dialMode "Decoy222"), which
# needs Linux: built from Parsabrg/Xray-core, its release zip the v26.11.9 one
# with only the xray binary rebuilt. The Android engine is the same source.
xray_version='v26.11.9-nebula.1'
xray_hash='bf2bca0e259c906ab7b837e7137876ff5af4d8ccf6910a2f94c77c3733021f7d'
hysteria_version='v2.14.1'
hysteria_hash='365d2ad2c8c3c5318930ed85f9ed2c204154af4159da327d44253f66fc200115'
# The DNS tunnel's engine (docs/runbooks/dns-tunnel.md): the same release Android ships.
cotten_version='v2026.11.04.181141-ac8e86e'
cotten_hash='4143045e0c6fa76d0a0d90451073802e688da209daa393ec12d26ab0d259a516'
# The DNS tunnel's other engines, the releases Android ships: StormDNS (MIT)
# and Nebula's Soar bridge (Apache-2.0, services/soar-bridge).
storm_version='v2026.05.13.223445-87348df'
storm_hash='072dc2d5b11e8f83af19edc77541cc641228dfdd374a449cb9f41ab31e764e81'
soar_version='soar-bridge-v0.2.7'
soar_hash='300450172c760759a0264c5ee1d59420a4a61f15daf268e9cdc6a85f74b24c17'
# Cloudflare WARP (patterniha/Aether, AGPL-3.0, built from Parsabrg/Aether with --socks-auth): the release Android ships,
# its static (musl) build, which runs on any distribution's C library.
aether_version='v2.5.4-nebula.1'
aether_hash='8c4695fe121adf4c479d85f991d3500a5f29a1ba03e5aabc0518e864aa8b96dd'

mkdir -p "$destination"
temporary="$(mktemp -d)"
trap 'rm -rf "$temporary"' EXIT

fetch() { # url, file, expected sha256
  curl -fsSL --retry 3 -o "$2" "$1"
  local actual
  actual="$(sha256sum "$2" | cut -d' ' -f1)"
  if [ "$actual" != "$3" ]; then
    echo "SHA-256 mismatch for $(basename "$2"): expected $3, got $actual" >&2
    exit 1
  fi
}

fetch "https://github.com/Parsabrg/Xray-core/releases/download/$xray_version/Xray-linux-64.zip" \
  "$temporary/xray.zip" "$xray_hash"
unzip -qo "$temporary/xray.zip" xray geoip.dat geosite.dat LICENSE -d "$destination"
# Its routing data, cut to what the app names (26 MB of every country).
python3 "$root/tool/trim_geodata.py" "$destination"

fetch "https://github.com/HyNetworks/hysteria/releases/download/app/$hysteria_version/hysteria-linux-amd64" \
  "$destination/hysteria" "$hysteria_hash"

fetch "https://github.com/WhiteDNS/CottenDNS/releases/download/$cotten_version/CottenDns_Client_Linux_AMD64.tar.gz"   "$temporary/cottendns.tar.gz" "$cotten_hash"
tar -xzf "$temporary/cottendns.tar.gz" -C "$temporary" "CottenDns_Client_Linux_AMD64_$cotten_version"
mv "$temporary/CottenDns_Client_Linux_AMD64_$cotten_version" "$destination/cottendns_client"

fetch "https://github.com/NullRoute1970/StormDNS/releases/download/$storm_version/StormDNS_Client_Linux_AMD64.tar.gz" \
  "$temporary/stormdns.tar.gz" "$storm_hash"
tar -xzf "$temporary/stormdns.tar.gz" -C "$temporary" "StormDNS_Client_Linux_AMD64_$storm_version"
mv "$temporary/StormDNS_Client_Linux_AMD64_$storm_version" "$destination/stormdns_client"

fetch "https://github.com/Parsabrg/nebula-vpn/releases/download/$soar_version/nebula-soar-linux-amd64" \
  "$destination/nebula_soar" "$soar_hash"

fetch "https://github.com/Parsabrg/Aether/releases/download/$aether_version/aether-linux-x86_64-musl.tar.gz"   "$temporary/aether.tar.gz" "$aether_hash"
# With its Psiphon ("Leave outside Iran"), which Aether finds beside it.
tar -xzf "$temporary/aether.tar.gz" -C "$temporary" aether pt/psiphon-tunnel-core
mv "$temporary/aether" "$destination/aether"
mv "$temporary/pt/psiphon-tunnel-core" "$destination/psiphon-tunnel-core"

chmod 755 "$destination/xray" "$destination/hysteria" "$destination/cottendns_client" \
  "$destination/stormdns_client" "$destination/nebula_soar" "$destination/aether" \
  "$destination/psiphon-tunnel-core"
# Which pins these are: tool/build_linux_packages.sh vendors again when this
# script changed, so a copy from before an engine pin moved is not shipped.
mkdir -p "$root/build"
sed 's/\r$//' "$root/tool/vendor_linux_runtime.sh" | sha256sum | cut -c1-64 > "$root/build/linux_runtime.pins"
echo "Linux runtime ready: $(ls "$destination" | tr '\n' ' ')"
