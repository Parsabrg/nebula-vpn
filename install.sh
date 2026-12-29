#!/usr/bin/env bash
# Nebula VPN server installer.
#
#   git clone <repository> nebula && cd nebula && sudo ./install.sh
#
# Takes a fresh Ubuntu/Debian server to a working Nebula: control plane, admin
# panel, VPN agent, Xray, Hysteria2 and WireGuard, with a certificate. It asks
# only for what it cannot decide: the domain, the administrator, and how email
# is sent. Safe to run again: anything already done is kept (secrets are never
# regenerated), so a rerun is also how to resume after a failure or update.
#
# Every prompt can be answered ahead of time for unattended runs:
#   NEBULA_DOMAIN, NEBULA_ADMIN_EMAIL, NEBULA_EMAIL_MODE (smtp|resend|skip),
#   NEBULA_SMTP_HOST, NEBULA_SMTP_PORT, NEBULA_SMTP_USERNAME, NEBULA_SMTP_PASSWORD,
#   NEBULA_RESEND_API_KEY, NEBULA_EMAIL_FROM, NEBULA_INSTALL_PROXY, NEBULA_ASSUME_YES=1
# (the admin panel's Settings change NEBULA_ADMIN_EMAIL later, on every server)
# Protocols (docs/runbooks/protocols.md): NEBULA_PROTOCOLS, and NEBULA_REALITY_SITE
# for the site REALITY borrows (default www.speedtest.net).
# Optional: NEBULA_ADMIN_ALLOW (addresses that may open the admin panel;
# default any; the panel's Settings change it later, and "any" here reopens
# it for an admin locked out), NEBULA_WG_CLIENT_POOL (WireGuard's range on a new install),
# NEBULA_CLOUDFLARE_DNS_TOKEN (a Cloudflare API token, docs/runbooks/
# dns-records.md: the control plane then makes its DNS records and CDN route
# itself; kept in the secrets folder, so later runs keep it),
# NEBULA_CDN_NAME (the CDN route's name: cdn.<domain> with a token, or "off"),
# NEBULA_OTHER_CDN_HOSTS (names on any other CDN, comma-separated),
# NEBULA_CDN_ECH (Encrypted Client Hello for the Cloudflare names, empty for
# none), NEBULA_ROUTE_ORDER ("direct", the default: apps try a server's own
# address first and the CDN as the backup; "cdn": the other way round): all on the
# panel's CDN page, which shows the origin to point them at,
# NEBULA_XRAY_HYSTERIA_HOP_PORTS (Hysteria2's hopping range, or empty for none),
# NEBULA_ALERT_EMAIL (where problems on any server are mailed: the admin
# email by default, or "off"),
# NEBULA_DNS_TUNNEL (whether each new server, this one included, gets a DNS
# tunnel of its own, the first free tN.<zone>: "on" by default, or "off"; the panel's
# Settings page changes it later, and Servers, DNS tunnel each server's),
# NEBULA_DAILY_TRAFFIC (whether each server's total traffic per day is kept, for
# 90 days, for the panel's Overview: "off" by default, or "on"; once changed on
# the panel's Settings page, that choice holds),
# NEBULA_DNS_UPSTREAMS (a joined server's resolver upstreams, as dnsproxy -u
# options: DNS over HTTPS and over TCP to 1.1.1.1/8.8.8.8 by default; the
# admin panel changes them later, on the server's Protocols page),
# NEBULA_SSH_KEY_ONLY ("yes" turns SSH password login off, only once this
# login used a key or a new key made here was saved; "no" keeps passwords;
# asked when unset, "no" without a terminal),
# NEBULA_ALERT_TRAFFIC_GB_PER_DAY (alert when the server moves more than this
# in and out a day: 300 by default, 0 is off),
# NEBULA_COUNTRY (the two-letter country the apps show this server's flag
# for, sent when it enrolls; found from the server's address by default; the
# panel's Servers page changes it later).
#
# Rebuilding a lost server from a backup, on a fresh one:
#   sudo ./install.sh --restore nebula-backup-<time>.tar.gz.age
# It asks for the backup key (or reads NEBULA_BACKUP_KEY_FILE) and nothing else.
#
# A lost or exposed backup key: a new one for backups from now on (shown once):
#   sudo ./install.sh --new-backup-key
#
# Updating to the newest release (a v* tag; or name one), then a rerun:
#   sudo ./install.sh --update [v0.1.34]
# (a joined server does this by itself once a day: nebula-update.timer)
#
# Removing Nebula from this server (certificates, engines, backups and
# anything not Nebula's are kept; on the first server a backup is taken first):
#   sudo ./install.sh --uninstall
#
# Changing which protocols this server offers, or their ports (firewall,
# nginx, WireGuard and the control plane follow):
#   sudo ./install.sh --configure
#
# Adding a second VPN server to an existing Nebula (the admin panel's "Add
# server" gives the token):
#   sudo ./install.sh --join https://api.example.com:8444 --token v1....
# Only the VPN half is installed there; users, the panel and backups stay on
# the first server, which this one enrols with.
set -euo pipefail
# Not the caller's: with 077 (hardened servers) the agent's own user could not
# read the code installed for it. Secrets are written under 077 below.
umask 022

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ETC=/etc/nebula
SECRETS=$ETC/secrets
# WireGuard's interface and port: a server with agent.env keeps its own (a
# restore, or one set up before this installer); a new one uses wg0 and 51820.
# Read again after a restore puts agent.env back.
wg_settings() {
  WGIF=$( { [ -f $ETC/agent.env ] && sed -n 's/^NEBULA_WG_INTERFACE=//p' $ETC/agent.env | tail -1; } || true)
  WGPORT=$( { [ -f $ETC/agent.env ] && sed -n 's/^NEBULA_WG_LISTEN_PORT=//p' $ETC/agent.env | tail -1; } || true)
  WGIF=${WGIF:-wg0}; WGPORT=${WGPORT:-51820}
}
wg_settings
# Working files and logs: a fresh private directory, not fixed names in
# /tmp that another local user could plant a symlink at. Left
# behind on failure for its logs; removed at the end.
WORK=$(mktemp -d /tmp/nebula-install.XXXXXX)
# set -e ends the run at any command that fails, and most of them print
# nothing: say where, unless die already said why.
SAID="" RESTORE_DIR=""
leaving() {
  [ -z "$RESTORE_DIR" ] || rm -rf "$RESTORE_DIR"
  if [ "$1" = 0 ]; then rm -rf "$WORK"; return; fi
  rmdir "$WORK" 2>/dev/null || true
  [ -n "$SAID" ] || [ "$1" = 130 ] || printf '%serror:%s stopped at: %s%s\n' "${red:-}" "${reset:-}" "${2%%$'\n'*}" \
    "$([ ! -d "$WORK" ] || echo " (logs in $WORK)")" >&2
}
trap 'leaving "$?" "$BASH_COMMAND"' EXIT
STATE=$ETC/install.conf
COMPOSE_FILE=$REPO/infrastructure/compose/production.yaml
PROJECT=nebula-production
XRAY_VERSION=26.12.22
HYSTERIA_VERSION=2.14.1
# From the publishers' own.dgst / hashes.txt, checked 2026-12-25.
declare -A XRAY_SHA=(
  [amd64]=70d9c5eaee8950b117c1a00ee118ae1e65d3bfd4217c7447a4b37b0cb9d7d34e
  [arm64]=8285bb6947cd549abdee391ec022860bdf1230a410b4fc57bd2ecbedbe9c4bd6
)
declare -A HYSTERIA_SHA=(
  [amd64]=365d2ad2c8c3c5318930ed85f9ed2c204154af4159da327d44253f66fc200115
  [arm64]=01dc94b66fbe0b59e8ccfcc9884bf86436f705aa85d5ad91b41e4392edc2ac18
)
# A joined server's resolver for the tunnels (the control plane runs AdGuard
# Home in its stack). Hashes of the release files, 2026-12-17.
DNSPROXY_VERSION=0.87.1
declare -A DNSPROXY_SHA=(
  [amd64]=44dbf6dd02085f669829072abb8af9c4bcc6a3db4f079e4c102a4b3439b6a1bc
  [arm64]=d4243c1095fc9149037de910c6a2a6a528ae87351d392298d8d96e34c6f5e0ac
)
# The DNS tunnel's server (plan 10), only where a delegated name is given:
# CottenDNS's own release, pinned; hashes from its SHA256SUMS.txt.
COTTENDNS_VERSION=2026.11.04.181141-ac8e86e
declare -A COTTENDNS_SHA=(
  [amd64]=29bc5ac8c381916bd74d09124e5b12b6f02f8ebcbca45f16e5605338c2ba89b8
  [arm64]=9a914821c75781f8c70b67c77e624327afd09ffdc2e3842c7ac2e8bf4b20dfa9
)
# The DNS tunnel's other engines and the router on port 53 that sends each
# name to its engine. StormDNS's own release (MIT), hashes from its
# SHA256SUMS.txt; Soar (Apache-2.0) through Nebula's own build
# (services/soar-bridge, released by .github/workflows/soar-bridge.yml);
# CottenRouter's own release (MIT), hashes from its SHA256SUMS.
STORMDNS_VERSION=2026.05.13.223445-87348df
declare -A STORMDNS_SHA=(
  [amd64]=a643b7aec20e0a1022541ef785de9c82b9aefbad15b8753366adc3253dd2113b
  [arm64]=1d761b2d5315fba571448eb433399a68b3cb0507b50498bfe6e8fa0cd31bd6e5
)
SOAR_BRIDGE_VERSION=0.2.9
declare -A SOAR_BRIDGE_SHA=(
  [amd64]=5787e71cf49925f765f3437c23e0913656703813e05fe8279732718db5db62d8
  [arm64]=1fb0ae2dbeed46940af7cf22b8da39b1875a60c49aa40edab1e4f4ad6be76f26
)
COTTENROUTER_VERSION=1.2.26
declare -A COTTENROUTER_SHA=(
  [amd64]=b31eb7b44e04d753df5399aa6ed0db143b75089d75ba94ab03c075c055bd25cc
  [arm64]=7ed78ddaa428ed089e9e74dd5254fccdf1c0721d1326236a9be9f644c21f2d34
)

bold=$'\e[1m'; green=$'\e[32m'; yellow=$'\e[33m'; red=$'\e[31m'; reset=$'\e[0m'
step() { printf '\n%s==> %s%s\n' "$bold" "$*" "$reset"; }
ok() { printf '%s  ok%s %s\n' "$green" "$reset" "$*"; }
warn() { printf '%s  warning:%s %s\n' "$yellow" "$reset" "$*"; }
die() { printf '%serror:%s %s\n' "$red" "$reset" "$*" >&2; SAID=1; exit 1; }

# ask VAR "Prompt" [default] [secret]: keeps a value already set (environment
# or a previous run), otherwise prompts.
# A service account; reuses its group when an uninstall left it behind.
system_user() {
  id "$1" >/dev/null 2>&1 && return
  local group=()
  getent group "$1" >/dev/null && group=(-g "$1")
  useradd --system --no-create-home --shell /usr/sbin/nologin "${group[@]}" "$1"
}

ask() {
  local var=$1 prompt=$2 default=${3:-} secret=${4:-} answer
  [ -n "${!var:-}" ] && return
  [ -t 0 ] || die "$var is not set and there is no terminal to ask on"
  while :; do
    if [ -n "$secret" ]; then
      read -rsp "$prompt: " answer; echo
    else
      read -rp "$prompt${default:+ [$default]}: " answer
    fi
    answer=${answer:-$default}
    [ -n "$answer" ] && break
    echo "  (required)"
  done
  printf -v "$var" '%s' "$answer"
}

confirm() {
  [ "${NEBULA_ASSUME_YES:-}" = 1 ] && return 0
  [ -t 0 ] || return 0
  local answer; read -rp "$1 [Y/n]: " answer
  [[ ! $answer =~ ^[Nn] ]]
}

# Whether [$1] is a domain of its own rather than a name under one: example.com,
# example.co.uk. ponytail: the usual two-part endings, not the public suffix list.
is_apex() { [[ $1 != *.*.* || $1 =~ ^[^.]+\.(ac|co|com|edu|gov|id|ne|net|or|org|sch)\.[a-z]{2}$ ]]; }

remember() {
  touch "$STATE"; chmod 0600 "$STATE"
  sed -i "/^$1=/d" "$STATE"; printf '%s=%q\n' "$1" "$2" >> "$STATE"
}

# nginx says why it did not start ("Address already in use") only in its
# journal, and never by whom: name the program holding its ports.
nginx_up() {
  systemctl reload-or-restart nginx 2>/dev/null && return
  local held
  held=$(ss -Hltnp '( sport = :80 or sport = :443 )' 2>/dev/null | awk '!/"nginx"/ {print "       " $4 "  " $6}')
  [ -z "$held" ] || die "nginx did not start: another program holds its port. Stop it, then rerun ./install.sh
$held"
  journalctl -u nginx --no-pager -n 5 -o cat >&2 || true
  die "nginx did not start"
}

# Post-quantum key exchange on every TLS site nginx serves (NEBULA_TLS_PQ):
# the hybrid X25519MLKEM768 group first, so a recorded session cannot be
# opened later by a quantum computer, then classical groups for older
# clients. auto (the default) turns it on where nginx's OpenSSL offers it:
# 3.5 or later, as Ubuntu 26.04 ships. One http-level file, so it covers
# every site, hand-made ones included. Set from the admin panel too.
tls_key_exchange() {
  local file=/etc/nginx/conf.d/nebula-tls-groups.conf head
  NEBULA_TLS_PQ=${NEBULA_TLS_PQ:-$(sed -n 's/^NEBULA_TLS_PQ=//p' "$STATE" 2>/dev/null | tail -1 || true)}
  NEBULA_TLS_PQ=${NEBULA_TLS_PQ:-auto}
  case "$NEBULA_TLS_PQ" in auto|on|off) ;; *) die "NEBULA_TLS_PQ is auto, on or off, not '$NEBULA_TLS_PQ'" ;; esac
  remember NEBULA_TLS_PQ "$NEBULA_TLS_PQ"
  head="# NEBULA_TLS_PQ=$NEBULA_TLS_PQ (install.sh). Changed from the admin panel or install.sh --configure."
  if [ "$NEBULA_TLS_PQ" != off ]; then
    printf '%s\nssl_ecdh_curve X25519MLKEM768:X25519:prime256v1;\n' "$head" > $file
    if nginx -t >/dev/null 2>&1; then ok "TLS groups: X25519MLKEM768 (post-quantum), then X25519, P-256"; return; fi
  fi
  # Named explicitly even when off: with OpenSSL 3.5 nginx's own default
  # already offers the hybrid group.
  printf '%s\nssl_ecdh_curve X25519:prime256v1;\n' "$head" > $file
  if [ "$NEBULA_TLS_PQ" = off ]; then ok "TLS groups: X25519, P-256 (post-quantum off)"
  elif nginx -t >/dev/null 2>&1; then
    # It was the group nginx refused, not something else in the configuration.
    [ "$NEBULA_TLS_PQ" = on ] && warn "NEBULA_TLS_PQ=on, but this nginx's OpenSSL cannot offer X25519MLKEM768 (needs 3.5+, Ubuntu 26.04); using X25519 and P-256"
    [ "$NEBULA_TLS_PQ" = auto ] && echo "  TLS groups: X25519, P-256. Post-quantum needs OpenSSL 3.5+ (Ubuntu 26.04)."
  fi
  return 0
}

# TCP congestion control for what this server sends (NEBULA_BBR, on by
# default): BBR keeps its speed on lossy lines such as mobile data, where the
# kernel's default, cubic, falls to a fraction of it. Another algorithm chosen
# by hand stays. Set from the admin panel too.
tcp_bbr() {
  local file=/etc/sysctl.d/98-nebula-bbr.conf was now
  NEBULA_BBR=${NEBULA_BBR:-$(sed -n 's/^NEBULA_BBR=//p' "$STATE" 2>/dev/null | tail -1 || true)}
  NEBULA_BBR=${NEBULA_BBR:-on}
  case "$NEBULA_BBR" in on|off) ;; *) die "NEBULA_BBR is on or off, not '$NEBULA_BBR'" ;; esac
  remember NEBULA_BBR "$NEBULA_BBR"
  was=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)
  printf '# NEBULA_BBR=%s (install.sh). Changed from the admin panel or install.sh --configure.\n' "$NEBULA_BBR" > $file
  if [ "$NEBULA_BBR" = off ]; then
    [ "$was" != bbr ] || sysctl -qw net.ipv4.tcp_congestion_control=cubic net.core.default_qdisc=fq_codel || true
  else
    case "$was" in cubic|reno|bbr) ;; *) echo "  TCP: ${was:-unknown}, set by hand, kept"; return 0 ;; esac
    modprobe tcp_bbr 2>/dev/null || true
    # A container cannot load it, and some kernels do not have it.
    if ! grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
      echo "  TCP: $was. This kernel does not offer BBR."; return 0
    fi
    printf 'net.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\n' >> $file
    echo tcp_bbr > /etc/modules-load.d/nebula-bbr.conf
    sysctl -q -p $file 2>/dev/null || true
  fi
  now=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)
  ok "TCP congestion control: $now"
  # A listening socket keeps the algorithm it was opened with.
  [ "$was" = "$now" ] || { restart_running nginx; restart_running nebula-xray; }
}

# A new backup key, shown once and deleted from the server when the operator
# has stored it elsewhere: a copy here would open every backup to whoever
# takes the server. Without a terminal it is kept in $ETC/backup-key.txt, so
# it is not lost, until a rerun shows it.
hand_over_key() {
  local key=$1 saved=""
  if [ "$key" != $ETC/backup-key.txt ]; then
    install -m 0600 "$key" $ETC/backup-key.txt; rm -f "$key"; key=$ETC/backup-key.txt
  fi
  if [ -t 0 ]; then
    cat <<EOF

${yellow}${bold}One thing only you can do: save the backup key.${reset}
Backups are encrypted with it, and it is the only way to open them. Keep it in
two places other than this server (a password manager and a printout).

  $(grep '^AGE-SECRET-KEY' "$key")

It is then deleted from this server.
EOF
    read -rp "Type 'saved' once it is stored elsewhere: " saved
    if [ "$saved" = saved ]; then
      shred -u "$key" 2>/dev/null || rm -f "$key"
      ok "backup key deleted from this server"
      return
    fi
  fi
  warn "the backup key is in $ETC/backup-key.txt. Copy it off this server, then run ./install.sh again to delete it"
}

compose() { docker compose -p "$PROJECT" --env-file "$ETC/compose.env" -f "$COMPOSE_FILE" "$@"; }

# Some images set the network up with ifupdown or NetworkManager and leave
# systemd-networkd on with nothing to manage. Its wait-online then never
# succeeds, and every start of the server holds the VPN back for two minutes.
# Left alone unless the service that does run the network is there to wait for.
network_wait() {
  local unit=systemd-networkd-wait-online.service links
  systemctl is-enabled -q "$unit" 2>/dev/null || return 0
  systemctl is-active -q networking || systemctl is-active -q NetworkManager || return 0
  links=$(networkctl list --no-legend --no-pager 2>/dev/null) || return 0
  [ -n "$links" ] && ! awk '$NF != "unmanaged" {found=1} END {exit !found}' <<<"$links" || return 0
  systemctl disable -q --now "$unit" 2>/dev/null || return 0
  systemctl reset-failed "$unit" 2>/dev/null || true
  ok "the server no longer waits two minutes at start for a network service it does not use"
}

# Adds WireGuard's NAT and client restrictions to a ufw before.rules file,
# once (marked), leaving everything else in it as it was. $1 is the outgoing
# interface, $2 the file.
WG_BLOCKED="0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.0.0.0/24 192.168.0.0/16 198.18.0.0/15 224.0.0.0/4 240.0.0.0/4"
wireguard_routing() {
  local wan=$1 file=$2 nat forward n
  grep -q 'nebula-wireguard' "$file" && return 0
  nat="# nebula-wireguard: clients' traffic leaves as this host\n*nat\n:POSTROUTING ACCEPT [0:0]\n-A POSTROUTING -s $WG_POOL -o $wan -j MASQUERADE\nCOMMIT\n"
  forward="# nebula-wireguard: not each other, not this host's networks\n-A ufw-before-forward -i $WGIF -o $WGIF -j REJECT\n"
  for n in $WG_BLOCKED; do forward+="-A ufw-before-forward -i $WGIF -d $n -j REJECT\n"; done
  forward+="-A ufw-before-input -i $WGIF -j REJECT\n"
  awk -v nat="$nat" -v fwd="$forward" '
    NR == 1 { printf "%s", nat }
    /^-A ufw-before-input -i lo -j ACCEPT/ && !done { printf "%s", fwd; done = 1 }
    { print }' "$file" > "$file.nebula" && cat "$file.nebula" > "$file" && rm -f "$file.nebula"
}
# ufw reload adds the nat rules of before.rules again without taking out the
# live ones, so every reload (this script's, relay-apply's) doubled them and a
# rule the file no longer has stayed live until a reboot. Run on the file as
# it is before changing it, and again before reloading: one copy each.
nat_live_clear() {
  command -v iptables >/dev/null || return 0
  awk 'prev ~ /^# nebula-/ && /^\*nat/ { n = 1 } n && /^-A / { print } n && /^COMMIT/ { n = 0 } { prev = $0 }' "$1" \
    | sort -u | while read -r rule; do
      # shellcheck disable=SC2086 # the rule's words, as written in the file
      while iptables -t nat -D ${rule#-A } 2>/dev/null; do :; done
    done
}
# The blocks marked [mark] ("# nebula-hysteria-hop..." through COMMIT), to be
# written again with what is set now.
drop_nat_blocks() {
  awk -v m="# $2" 'index($0, m) == 1 { skip = 1 } !skip { print } skip && /^COMMIT/ { skip = 0 }' "$1" \
    > "$1.nebula" && cat "$1.nebula" > "$1" && rm -f "$1.nebula"
}
# Hysteria2 port hopping: UDP to any port of [hop] ("20000-50000") is
# redirected to Hysteria2's own port. Filtering sees the redirected port,
# which is already open, so the range opens nothing else.
hysteria_hop() {
  local wan=$1 file=$2 hop=$3 port=$4 rule
  grep -q "nebula-hysteria-hop: Hysteria2 answers on $hop " "$file" && return 0
  rule="# nebula-hysteria-hop: Hysteria2 answers on $hop too\n*nat\n:PREROUTING ACCEPT [0:0]\n"
  rule+="-A PREROUTING -i $wan -p udp --dport ${hop/-/:} -j REDIRECT --to-ports $port\nCOMMIT\n"
  awk -v r="$rule" 'NR == 1 { printf "%s", r } { print }' "$file" > "$file.nebula" \
    && cat "$file.nebula" > "$file" && rm -f "$file.nebula"
}
# A joined server's WireGuard clients use its resolver: DNS to the tunnel's
# gateway ($3) is redirected to the resolver's port there, and only WireGuard may
# reach it. Once (marked).
wireguard_dns() {
  local wan=$1 file=$2 gw=$3 nat="" fwd="" proto
  grep -q 'nebula-wg-dns' "$file" && return 0
  nat="# nebula-wg-dns: WireGuard clients' DNS to this server's resolver\n*nat\n:PREROUTING ACCEPT [0:0]\n"
  for proto in udp tcp; do
    nat+="-A PREROUTING -i $WGIF -d $gw -p $proto --dport 53 -j REDIRECT --to-ports 5354\n"
    fwd+="-A ufw-before-input -i $WGIF -d $gw -p $proto --dport 5354 -j ACCEPT\n"
  done
  nat+="COMMIT\n"
  awk -v nat="$nat" -v fwd="$fwd" -v reject="-A ufw-before-input -i $WGIF -j REJECT" '
    NR == 1 { printf "%s", nat }
    $0 == reject && !done { printf "%s", fwd; done = 1 }
    { print }' "$file" > "$file.nebula" && cat "$file.nebula" > "$file" && rm -f "$file.nebula"
}
# The tunnels' DNS address (198.18.0.53), dialled by this host itself, goes
# to its resolver: Hysteria2 sends its clients' lookups there (Xray has its
# own redirect). Once (marked).
local_dns_redirect() {
  local file=$1 nat proto
  grep -q 'nebula-local-dns' "$file" && return 0
  nat="# nebula-local-dns: this host's own lookups to 198.18.0.53 reach its resolver\n*nat\n:OUTPUT ACCEPT [0:0]\n"
  for proto in udp tcp; do
    nat+="-A OUTPUT -d 198.18.0.53/32 -p $proto --dport 53 -j DNAT --to-destination 127.0.0.1:5354\n"
  done
  nat+="COMMIT\n"
  awk -v nat="$nat" 'NR == 1 { printf "%s", nat } { print }' "$file" > "$file.nebula" \
    && cat "$file.nebula" > "$file" && rm -f "$file.nebula"
}
api() { compose exec -T api nebula-api "$@"; }

# Downloads that fail from some networks (PyPI's file host and GitHub are slow
# or blocked from Iran) go through NEBULA_INSTALL_PROXY when one is given.
fetch() { curl -fsSL --retry 3 -m 600 ${NEBULA_INSTALL_PROXY:+--proxy "$NEBULA_INSTALL_PROXY"} "$@"; }

case "${1:-}" in -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;; esac
[ "$(id -u)" = 0 ] || die "run as root: sudo ./install.sh"
# Two runs at once recreate the same containers and collide, leaving them
# stopped. The lock is released when this process exits.
exec 9>/run/nebula-install.lock
# A change from the admin panel (NEBULA_CODES_FILE) waits for its turn: a new
# server is given its CDN name while its first install still runs.
if [ -n "${NEBULA_CODES_FILE:-}" ]; then wait=(-w 1200); else wait=(-n); fi
flock "${wait[@]}" 9 || die "another ./install.sh is already running; wait for it to finish"
# Older ones ship a polkit that cannot read the rule letting Nebula's agent
# restart the VPN services: the install would stop halfway.
command -v apt-get >/dev/null && ( . /etc/os-release
  case "${ID:-}" in ubuntu) least=24.04 ;; debian) least=12 ;; *) exit 0 ;; esac
  [ -z "${VERSION_ID:-}" ] || dpkg --compare-versions "$VERSION_ID" ge "$least" ) \
  || die "this installer needs Ubuntu 24.04 or newer, or Debian 12 or newer"
case "$(uname -m)" in
  x86_64) ARCH=amd64 ;; aarch64|arm64) ARCH=arm64 ;;
  *) die "unsupported CPU architecture $(uname -m)" ;;
esac
# An offline install from a signed release bundle (plan 6; docs/runbooks/
# offline-bundle.md): sudo ./install.sh --bundle <file> [--join ...]. Checked
# against the release's SHA256SUMS.txt and signature beside it, then unpacked
# afresh: the images, binaries and wheels come only from the checked file.
BUNDLE="" PAYLOAD=""
if [ "${1:-}" = --bundle ]; then
  bundle=${2:?usage: sudo ./install.sh --bundle <bundle file> [--join ...]}; shift 2
  [ "$ARCH" = amd64 ] || die "bundles are built for amd64 servers; install this one online"
  [ -f "$bundle" ] || die "no bundle at $bundle"
  dir=$(cd "$(dirname "$bundle")" && pwd); name=$(basename "$bundle")
  signers=${NEBULA_RELEASE_SIGNERS:-$REPO/docs/release-signers}
  [ -f "$dir/SHA256SUMS.txt" ] && [ -f "$dir/SHA256SUMS.txt.sig" ] \
    || die "put the release's SHA256SUMS.txt and SHA256SUMS.txt.sig beside $name"
  ssh-keygen -Y verify -f "$signers" -I releases@nebula-vpn -n nebula-release \
    -s "$dir/SHA256SUMS.txt.sig" < "$dir/SHA256SUMS.txt" >/dev/null 2>&1 \
    || die "SHA256SUMS.txt does not carry the release key's signature"
  line=$(grep -E "^[0-9a-f]{64} [ *]?$name\$" "$dir/SHA256SUMS.txt" || true)
  [ -n "$line" ] || die "$name is not listed in SHA256SUMS.txt"
  (cd "$dir" && printf '%s\n' "$line" | sha256sum -c --quiet) || die "$name does not match SHA256SUMS.txt"
  BUNDLE=$dir/$name PAYLOAD=/var/lib/nebula/bundle
  rm -rf $PAYLOAD; install -d -m 0700 $PAYLOAD
  tar -xzf "$BUNDLE" -C $PAYLOAD --strip-components=2 nebula/bundle || die "the bundle could not be unpacked"
fi
# A mistyped option would otherwise run a full install.
case "${1:-}" in
  ""|--update|--uninstall|--new-backup-key|--restore|--configure|--join) ;;
  *) die "unknown option $1 (sudo ./install.sh --help lists them)" ;;
esac
# A download, or the same file from the bundle: $1 is where it goes, $2 its URL.
get() { if [ -n "$PAYLOAD" ]; then cp "$PAYLOAD/$(basename "$2")" "$1"; else fetch -o "$1" "$2"; fi; }
# Whether this server reaches the internet over IPv6. Where it does not, its
# resolver must not answer IPv6 addresses: clients try those first, through
# the tunnel to a server that cannot reach them, and fail (curl outright,
# browsers after a slow fallback).
reaches_ipv6() {
  curl -6 -fsS -m 6 -o /dev/null https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null \
    || curl -6 -fsS -m 6 -o /dev/null https://www.google.com/generate_204 2>/dev/null
}
if [ "${1:-}" = --update ]; then
  # A release, not whatever main holds: the newest v* tag, or the one given.
  # Shows what changed, then installs from it as a rerun would.
  g() { git -c safe.directory="$REPO" -C "$REPO" "$@"; }
  g rev-parse --git-dir >/dev/null 2>&1 || die "$REPO is not a git checkout: copy the release here, then run sudo ./install.sh"
  [ -z "$(g status --porcelain --untracked-files=no)" ] || die "$REPO has local changes (git status); undo or commit them first"
  # A clone made with --depth lacks the history that tells which is newer.
  deepen=""; [ "$(g rev-parse --is-shallow-repository)" = false ] || deepen=--unshallow
  HTTPS_PROXY=${NEBULA_INSTALL_PROXY:-} g fetch -q --tags $deepen origin || die "could not fetch the releases"
  tag=${2:-$(g tag -l 'v*' --sort=-v:refname | awk 'NR == 1')}
  g rev-parse -q --verify "refs/tags/$tag" >/dev/null || die "there is no release ${tag:-at all}"
  # Signed by the release key, checked against the signers this checkout
  # already had: whoever can push a tag cannot also run code here as root.
  if [ -f "$REPO/docs/release-tag-signers" ]; then
    signers=$(mktemp); cp "$REPO/docs/release-tag-signers" "$signers"
    g -c gpg.format=ssh -c gpg.ssh.allowedSignersFile="$signers" verify-tag "$tag" >/dev/null 2>&1       || { rm -f "$signers"; die "$tag is not signed by the release key (docs/release-tag-signers); not installing it"; }
    rm -f "$signers"
  fi
  # Already there: nothing to do (the daily update on joined servers).
  [ "$(g rev-parse HEAD)" != "$(g rev-parse "refs/tags/$tag^{commit}")" ]     || { echo "Already on $tag"; exit 0; }
  # Never backwards: older code than the database's migrations would not start.
  # Ahead of it already (a checkout of main): nothing newer, not a failure,
  # or the daily update unit shows failed until the next release.
  ! g merge-base --is-ancestor "refs/tags/$tag" HEAD \
    || { echo "Already past $tag ($(g describe --tags --match 'v*' --always)): nothing newer"; exit 0; }
  g merge-base --is-ancestor HEAD "refs/tags/$tag" \
    || die "$tag is not newer than this checkout ($(g describe --tags --match 'v*' --always)); wait for the next release"
  step "Updating $(g describe --tags --match 'v*' --always) to $tag"
  g log --oneline --no-decorate HEAD.."refs/tags/$tag" | awk 'NR <= 40'
  echo "Release notes: $REPO/CHANGELOG.md"
  g -c advice.detachedHead=false checkout -q "refs/tags/$tag"
  rm -rf "$WORK"
  exec "$REPO/install.sh"
fi
if [ "${1:-}" = --uninstall ]; then
  # Takes Nebula off this server, so it can be installed again from nothing
  # or given back. Kept: TLS certificates, the engines in /usr/local/bin (a
  # personal Xray may use them too), backups in /var/backups/nebula, this
  # checkout, and everything that is not Nebula's.
  control=""; [ -f $ETC/compose.env ] && control=1
  want=remove; [ -n "$control" ] && want=delete-database
  if [ "${NEBULA_UNINSTALL:-}" != "$want" ]; then
    [ -t 0 ] || die "set NEBULA_UNINSTALL=$want to remove Nebula without a terminal"
    [ -n "$control" ] && warn "this server holds the database: every account, device and setting goes (a backup is taken first)"
    read -rp "Type $want to remove Nebula from this server: " a
    [ "$a" = "$want" ] || die "nothing removed"
  fi
  if [ -n "$control" ]; then
    step "Backing up first"
    systemctl start nebula-backup.service || die "the backup failed: nothing removed"
    ls -t /var/backups/nebula/nebula-backup-*.age 2>/dev/null | head -1
    step "Removing the main server's services"
    docker compose -p nebula-production --env-file $ETC/compose.env \
      -f "$REPO/infrastructure/compose/production.yaml" down -v --remove-orphans || true
  fi
  step "Removing Nebula's services"
  for unit in /etc/systemd/system/nebula-*; do
    [ -e "$unit" ] || continue
    systemctl disable --now "$(basename "$unit")" >/dev/null 2>&1 || true
    rm -rf "$unit"
  done
  systemctl disable --now "wg-quick@$WGIF" >/dev/null 2>&1 || true
  systemctl daemon-reload
  rm -f "/etc/wireguard/$WGIF.conf" /etc/sysctl.d/99-nebula-forward.conf /etc/sysctl.d/98-nebula-bbr.conf /etc/modules-load.d/nebula-bbr.conf /etc/polkit-1/rules.d/49-nebula-xray-agent.rules
  rm -rf $ETC /var/lib/nebula /opt/nebula-vpn-agent /opt/nebula-awscli
  # nebula-xray: the XHTTP site's name on servers set up before this installer.
  rm -f /etc/nginx/sites-enabled/nebula /etc/nginx/sites-available/nebula /etc/nginx/sites-available/nebula-acme \
    /etc/nginx/sites-enabled/nebula-xray /etc/nginx/sites-available/nebula-xray \
    /etc/nginx/conf.d/xray-8445.conf /etc/nginx/conf.d/nebula-ratelimit.conf /etc/nginx/conf.d/nebula-sub-log.conf \
    /etc/nginx/conf.d/nebula-tls-groups.conf \
    /etc/nginx/snippets/nebula-* /etc/nginx/snippets/cloudflare-real-ip.conf
  if [ -f /etc/apparmor.d/local/wg ] && grep -q '^# Nebula VPN' /etc/apparmor.d/local/wg; then
    rm -f /etc/apparmor.d/local/wg; apparmor_parser -r /etc/apparmor.d/wg 2>/dev/null || true
  fi
  if command -v nginx >/dev/null; then nginx -t >/dev/null 2>&1 && systemctl reload nginx 2>/dev/null || true; fi
  step "Firewall"
  # Rules marked nebula, then the blocks the installer added to before.rules:
  # each "# nebula-..." block, those for Nebula's WireGuard interface and the
  # nebula-xray user.
  if command -v ufw >/dev/null; then
    while n=$(ufw status numbered | grep -E '# nebula' | head -1 | sed -E 's/^\[ *([0-9]+)\].*/\1/'); [ -n "$n" ]; do
      ufw --force delete "$n" >/dev/null || break
    done
    # The live nat rules first: ufw reload does not take them out.
    [ -f /etc/ufw/before.rules ] && nat_live_clear /etc/ufw/before.rules
    for f in /etc/ufw/before.rules /etc/ufw/before6.rules; do
      [ -f "$f" ] || continue
      cp "$f" "$f.before-nebula-uninstall"
      awk -v wg="$WGIF" '
        /^# nebula-/ { pending = 1; next }
        pending && $0 == "*nat" { innat = 1; pending = 0; next }
        { pending = 0 }
        innat { if ($0 == "COMMIT") innat = 0; next }
        index($0, "-i " wg " ") || index($0, "-o " wg " ") || /uid-owner nebula-xray/ { next }
        { print }' "$f.before-nebula-uninstall" > "$f"
    done
    ufw reload >/dev/null || warn "ufw did not reload; the old rules are in /etc/ufw/*.before-nebula-uninstall"
  fi
  for u in nebula-agent nebula-xray nebula-cottendns nebula-stormdns nebula-soar nebula-dnsrouter; do userdel "$u" >/dev/null 2>&1 || true; done
  # userdel leaves a user's group while another user is in it.
  for g in nebula-agent nebula-xray nebula-cottendns nebula-stormdns nebula-soar nebula-dnsrouter nebula-secrets; do groupdel "$g" >/dev/null 2>&1 || true; done
  ok "Nebula removed. To install again: sudo ./install.sh (or --join, or --restore <backup>)"
  [ -z "$control" ] && echo "  The first server still lists this one: set it Out of service in the admin panel (Servers → Manage)."
  exit 0
fi
if [ "${1:-}" = --new-backup-key ]; then
  # A lost or exposed backup key: backups from now on use a new one. Older
  # backups still open only with the key they were made with.
  grep -qs '^NEBULA_BACKUP_AGE_RECIPIENT=' $ETC/backup.env \
    || die "this server takes no backups (a joined server's are on the first server)"
  [ -f $ETC/backup-key.txt ] \
    && die "$ETC/backup-key.txt holds a key not saved yet; rerun sudo ./install.sh to save it first"
  step "New backup key"
  key=$(mktemp -d)/backup-key.txt
  (umask 077; age-keygen -o "$key" 2>/dev/null)
  sed -i '/^NEBULA_BACKUP_AGE_RECIPIENT=/d' $ETC/backup.env
  printf 'NEBULA_BACKUP_AGE_RECIPIENT=%s\n' "$(age-keygen -y "$key")" >> $ETC/backup.env
  systemctl start nebula-backup.service || warn "the backup failed: journalctl -u nebula-backup.service"
  ok "new backups open only with the new key. Older ones open with the key they were made with"
  hand_over_key "$key"
  exit 0
fi
if [ "${1:-}" = --restore ]; then
  backup=${2:?usage: sudo ./install.sh --restore <backup file>}
  [ -f "$backup" ] || die "no backup at $backup"
  # Configuration without a database is a restore that stopped: run it again.
  [ -f $ETC/compose.env ] && docker volume inspect ${PROJECT}_postgres-data >/dev/null 2>&1 \
    && die "this server already has an installation; restore onto a fresh one"
  # A joined VPN server has agent.env and keys but no compose.env: a restore
  # would overwrite them with the control plane's.
  [ -f $ETC/agent.env ] && [ ! -f $ETC/compose.env ] \
    && die "this server is a joined VPN server; restore onto a fresh one"
  step "Unpacking the backup"
  apt-get -qq update && apt-get -qq install -y age >/dev/null
  key=${NEBULA_BACKUP_KEY_FILE:-}
  if [ -z "$key" ]; then
    [ -t 0 ] || die "set NEBULA_BACKUP_KEY_FILE to the backup key file"
    read -rsp "Backup key (the AGE-SECRET-KEY-... line you saved): " secret; echo
    key=$(mktemp); printf '%s\n' "$secret" > "$key"; unset secret
  fi
  # The decrypted database and keys: gone however the run ends (leaving; a
  # retry decrypts again).
  RESTORE_DIR=$(mktemp -d /root/nebula-restore.XXXXXX)
  opened=1
  age --decrypt -i "$key" "$backup" | tar -xzf - -C "$RESTORE_DIR" || opened=""
  # Not kept on the server, even when it did not fit: encrypting needs only
  # the public half, which backup.env already names. A copy would open every backup.
  [ -z "${NEBULA_BACKUP_KEY_FILE:-}" ] && rm -f "$key"
  [ -n "$opened" ] || { rm -rf "$RESTORE_DIR"; die "that key does not open this backup"; }
  install -d -m 0755 $ETC
  cp -a "$RESTORE_DIR/config/." $ETC/
  wg_settings
  getent group nebula-secrets >/dev/null || groupadd --gid 9443 nebula-secrets
  install -d -o root -g nebula-secrets -m 0750 $SECRETS
  cp -a "$RESTORE_DIR/secrets/." $SECRETS/
  ok "configuration and keys restored. The database follows once it is running"
fi

CONFIGURE=""
[ "${1:-}" = --configure ] && CONFIGURE=1
JOIN_URL="" JOIN_TOKEN=""
if [ "${1:-}" = --join ]; then
  JOIN_URL=${2:-}; [ "${3:-}" = --token ] && JOIN_TOKEN=${4:-}
  [[ $JOIN_URL == https://* ]] && [ -n "$JOIN_TOKEN" ] \
    || die "usage: sudo ./install.sh --join https://<your API address> --token <token from Add server>"
  JOIN_URL=${JOIN_URL%/}
fi

install -d -m 0755 $ETC
# Saved answers fill in only what the environment did not give.
GIVEN_EMAIL_MODE=${NEBULA_EMAIL_MODE:-}
if [ -f "$STATE" ]; then
  while IFS= read -r line; do
    name=${line%%=*}
    if [[ $name =~ ^NEBULA_[A-Z_]+$ ]] && [ -z "${!name:-}" ]; then
      # Written with %q; a file written by hand may hold an unquoted space.
      words=(); eval "words=(${line#*=})"; printf -v "$name" '%s' "${words[*]}"
    fi
  done < "$STATE"
fi

# A rerun on a server that joined stays a joined server.
JOIN_URL=${JOIN_URL:-${NEBULA_JOIN_URL:-}}
[ -n "$JOIN_URL" ] && remember NEBULA_JOIN_URL "$JOIN_URL"

cat <<EOF
${bold}Nebula VPN installer${reset}${JOIN_URL:+ (adding a server to $JOIN_URL)}
Installs into $REPO. Answers are saved in $STATE, so a rerun asks nothing twice.
EOF

# --- Questions first, so the rest runs unattended --------------------------

step "Server address"
PUBLIC_IP=$(curl -4 -fsS -m 10 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | sed -n 's/^ip=//p' || true)
[ -n "$PUBLIC_IP" ] || PUBLIC_IP=$(curl -4 -fsS -m 10 https://ifconfig.me 2>/dev/null || true)
[ -n "$PUBLIC_IP" ] || die "could not find this server's public IPv4 address"
echo "This server's public address is $PUBLIC_IP."
if [ -n "$JOIN_URL" ]; then
  echo "This server needs a name of its own that clients connect to, e.g. vpn2.example.com."
else
  echo "Nebula needs a domain name you control, e.g. vpn.example.com. It serves:"
  echo "  panel.<domain>  the admin panel"
  echo "  api.<domain>    the API the apps talk to"
  echo "  <domain>        the VPN itself"
fi
ask NEBULA_DOMAIN "Domain for this server (e.g. vpn.example.com)"
NEBULA_DOMAIN=${NEBULA_DOMAIN,,}; NEBULA_DOMAIN=${NEBULA_DOMAIN%.}
[[ $NEBULA_DOMAIN =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]] || die "'$NEBULA_DOMAIN' is not a domain name"
remember NEBULA_DOMAIN "$NEBULA_DOMAIN"
PANEL=panel.$NEBULA_DOMAIN; APIHOST=api.$NEBULA_DOMAIN
# A joined server has one name, and its certificate only that one.
if [ -n "$JOIN_URL" ]; then CERTNAME=$NEBULA_DOMAIN; NAMES=("$NEBULA_DOMAIN"); else
  CERTNAME=$PANEL; NAMES=("$NEBULA_DOMAIN" "$PANEL" "$APIHOST"); fi
CERT=/etc/letsencrypt/live/$CERTNAME
# The CDN route (infrastructure/nginx/README.md): a Cloudflare-proxied name
# for apps that cannot reach this server's own address. With a Cloudflare
# token the control plane makes all of it -- the record, the rules, the
# zone's settings -- so a first server gets cdn.<domain> unless
# NEBULA_CDN_NAME names another or says "off". Without a token it is off
# unless named (and then made at Cloudflare by hand). A joined server is given
# its own by the control plane (server_cdn.py), and keeps it on a rerun.
CDN=""
if [ -z "$JOIN_URL" ]; then
  if [ -z "${NEBULA_CDN_NAME:-}" ] && { [ -n "${NEBULA_CLOUDFLARE_DNS_TOKEN:-}" ] || [ -s $SECRETS/cloudflare_dns_token ]; }; then
    # One label under the zone: Cloudflare's free certificate covers
    # *.<zone> and nothing deeper. vpn.example.org -> cdn-vpn.example.org;
    # a domain that is itself the zone (example.org) -> cdn.example.org.
    if is_apex "$NEBULA_DOMAIN"; then
      NEBULA_CDN_NAME=cdn.$NEBULA_DOMAIN
    else
      NEBULA_CDN_NAME=cdn-${NEBULA_DOMAIN%%.*}.${NEBULA_DOMAIN#*.}
    fi
  fi
fi
if [ -n "${NEBULA_CDN_NAME:-}" ]; then
  NEBULA_CDN_NAME=${NEBULA_CDN_NAME,,}
  [ "$NEBULA_CDN_NAME" = off ] || [[ $NEBULA_CDN_NAME =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]] \
    || die "NEBULA_CDN_NAME '$NEBULA_CDN_NAME' is not a domain name (or off)"
  remember NEBULA_CDN_NAME "$NEBULA_CDN_NAME"
  [ "$NEBULA_CDN_NAME" = off ] || CDN=$NEBULA_CDN_NAME
fi
# New installs also serve the panel, API and XHTTP on TCP 443 (nginx picks the
# site by name) and Hysteria2 on UDP 443. An existing server keeps the ports
# its apps know (docs/runbooks/port-443.md).
# A server rebuilt from scratch keeps the port its apps and relays know when
# given as NEBULA_XRAY_PUBLIC_PORT (e.g. 8445 where a relay forwards 443).
if [ -f $ETC/agent.env ]; then
  XPORT=$(sed -n 's/^NEBULA_XRAY_PUBLIC_PORT=//p' $ETC/agent.env | tail -1); XPORT=${XPORT:-8445}
else
  XPORT=${NEBULA_XRAY_PUBLIC_PORT:-443}
  [[ $XPORT =~ ^(443|8445)$ ]] || die "NEBULA_XRAY_PUBLIC_PORT is 443 or 8445"
fi
# The panel and API stay on 443 when XHTTP alone is moved off it (--configure).
if [ "$XPORT" = 443 ] || grep -qsx 'NEBULA_ADMIN_PUBLIC_URL=https://[^:]*' $ETC/compose.env; then WEB=""; else WEB=":8444"; fi
# The bundle's panel image carries no public address of its own, which only
# a panel on 443 does without. A joined server has no panel.
[ -z "$BUNDLE" ] || [ -z "$WEB" ] || [ -n "$JOIN_URL" ] \
  || die "a bundle installs the first server on port 443; this one uses 8444, so install it online"

step "Administrator"
ask NEBULA_ADMIN_EMAIL "Admin email$([ -n "$JOIN_URL" ] && echo " (for certificate expiry notices)")"
[[ $NEBULA_ADMIN_EMAIL == *@*.* ]] || die "'$NEBULA_ADMIN_EMAIL' is not an email address"
remember NEBULA_ADMIN_EMAIL "$NEBULA_ADMIN_EMAIL"

if [ -z "$JOIN_URL" ]; then
step "Email delivery"
# A choice saved by an earlier run is shown and can be changed; a skip is
# asked again outright. Settings saved in the admin panel (Settings > Email)
# take precedence over these once saved there.
if [ -n "${NEBULA_EMAIL_MODE:-}" ] && [ "$NEBULA_EMAIL_MODE" != skip ] && [ -z "$GIVEN_EMAIL_MODE" ] && [ -t 0 ]; then
  echo "Email is sent with $NEBULA_EMAIL_MODE, from $NEBULA_EMAIL_FROM."
  read -rp "Change it? [y/N]: " change
  if [[ $change =~ ^[Yy] ]]; then
    unset NEBULA_EMAIL_MODE NEBULA_EMAIL_FROM NEBULA_SMTP_HOST NEBULA_SMTP_PORT NEBULA_SMTP_USERNAME
    rm -f $SECRETS/smtp_password $SECRETS/resend_api_key
  fi
fi
if [ -z "${NEBULA_EMAIL_MODE:-}" ] || { [ "$NEBULA_EMAIL_MODE" = skip ] && [ -z "$GIVEN_EMAIL_MODE" ] && [ -t 0 ]; }; then
  echo "Nebula emails people their activation and password-reset links."
  echo "  1) SMTP server (Gmail, Zoho, your host's mail server, ...)"
  echo "  2) Resend (resend.com API key)"
  echo "  3) Skip for now (set it later in the admin panel, Settings > Email, or rerun this)"
  unset NEBULA_EMAIL_MODE
  ask NEBULA_EMAIL_MODE "Choose 1, 2 or 3" 3
  case $NEBULA_EMAIL_MODE in 1|smtp) NEBULA_EMAIL_MODE=smtp ;; 2|resend) NEBULA_EMAIL_MODE=resend ;; *) NEBULA_EMAIL_MODE=skip ;; esac
fi
case $NEBULA_EMAIL_MODE in
  smtp)
    ask NEBULA_SMTP_HOST "SMTP host (e.g. smtp.gmail.com)"
    ask NEBULA_SMTP_PORT "SMTP port" 587
    ask NEBULA_SMTP_USERNAME "SMTP username" "$NEBULA_ADMIN_EMAIL"
    [ -s $SECRETS/smtp_password ] || ask NEBULA_SMTP_PASSWORD "SMTP password (hidden)" "" secret
    ask NEBULA_EMAIL_FROM "Send emails from" "Nebula VPN <$NEBULA_SMTP_USERNAME>"
    remember NEBULA_SMTP_HOST "$NEBULA_SMTP_HOST"; remember NEBULA_SMTP_PORT "$NEBULA_SMTP_PORT"
    remember NEBULA_SMTP_USERNAME "$NEBULA_SMTP_USERNAME" ;;
  resend)
    [ -s $SECRETS/resend_api_key ] || ask NEBULA_RESEND_API_KEY "Resend API key (hidden)" "" secret
    # Resend sends only from a domain verified in the Resend account, and
    # fails every email otherwise. People usually verify the parent domain.
    echo "The sender must be on a domain verified in your Resend account (Domains page)."
    parent=$NEBULA_DOMAIN; is_apex "$parent" || parent=${parent#*.}
    ask NEBULA_EMAIL_FROM "Send emails from" "Nebula VPN <no-reply@$parent>" ;;
  *) NEBULA_EMAIL_FROM=${NEBULA_EMAIL_FROM:-"Nebula VPN <no-reply@$NEBULA_DOMAIN>"} ;;
esac
remember NEBULA_EMAIL_MODE "$NEBULA_EMAIL_MODE"; remember NEBULA_EMAIL_FROM "$NEBULA_EMAIL_FROM"

step "Backups off this server"
if [ -z "${NEBULA_BACKUP_OFFSITE:-}" ] && [ -t 0 ]; then
  echo "Backups are encrypted and kept on this server. A copy elsewhere is safe if you lose this server."
  echo "  1) Backblaze B2 (or any S3-compatible bucket)"
  echo "  2) Keep them on this server only"
  ask NEBULA_BACKUP_OFFSITE "Choose 1 or 2" 1
fi
case ${NEBULA_BACKUP_OFFSITE:-local} in 1|b2) NEBULA_BACKUP_OFFSITE=b2 ;; *) NEBULA_BACKUP_OFFSITE=local ;; esac
if [ "$NEBULA_BACKUP_OFFSITE" = b2 ]; then
  ask NEBULA_BACKUP_B2_BUCKET "Bucket name"
  ask NEBULA_BACKUP_B2_ENDPOINT "S3 endpoint (e.g. https://s3.us-west-004.backblazeb2.com)"
  [ -s $SECRETS/b2_key_id ] || ask NEBULA_BACKUP_B2_KEY_ID "Application key ID"
  [ -s $SECRETS/b2_application_key ] || ask NEBULA_BACKUP_B2_APPLICATION_KEY "Application key (hidden)" "" secret
  remember NEBULA_BACKUP_B2_BUCKET "$NEBULA_BACKUP_B2_BUCKET"
  remember NEBULA_BACKUP_B2_ENDPOINT "$NEBULA_BACKUP_B2_ENDPOINT"
else
  warn "backups stay on this server only: if it is lost, so are they. Choose a bucket later in the admin panel (Settings > Backups), or rerun and choose 1."
fi
remember NEBULA_BACKUP_OFFSITE "$NEBULA_BACKUP_OFFSITE"
fi

step "Network check"
if [ -z "$BUNDLE" ] && [ -z "${NEBULA_INSTALL_PROXY:-}" ] && \
   [ "$(curl -s -o /dev/null -m 20 -w '%{http_code}' https://files.pythonhosted.org/packages/ || true)" = 000 ]; then
  echo "This server cannot reach PyPI's download host, which the build needs."
  echo "Give an HTTP proxy that can (e.g. http://127.0.0.1:10809), or leave empty to try anyway."
  read -rp "HTTP proxy: " NEBULA_INSTALL_PROXY || true
fi
if [ -n "${NEBULA_INSTALL_PROXY:-}" ]; then remember NEBULA_INSTALL_PROXY "$NEBULA_INSTALL_PROXY"; ok "downloads go through $NEBULA_INSTALL_PROXY"; else ok "direct"; fi

# --- Packages and Docker -----------------------------------------------------

step "Installing packages"
export DEBIAN_FRONTEND=noninteractive
apt-get -qq update
apt-get -qq install -y ca-certificates curl openssl nginx certbot wireguard-tools python3-venv unzip acl ufw age fail2ban unattended-upgrades polkitd >/dev/null
# Host hardening the first server got by hand (production-readiness audit H-1
# and M-5): fail2ban's sshd jail (on by default in Debian/Ubuntu), security
# updates installed daily, and swap on a small server with none.
systemctl enable --now fail2ban >/dev/null 2>&1 || warn "fail2ban did not start: journalctl -u fail2ban"
# SSH password login: the operator's choice, never made for them. Off is
# safer (a password is something anyone can keep guessing), but only a key
# the operator actually holds may replace it: a key a provider put on the
# server at creation may be one they no longer have. So passwords go only
# when this very login used a key, or after the operator has saved a new key
# made here (shown once, then deleted from the server, like the backup key).
# NEBULA_SSH_KEY_ONLY: yes, no, or unset to be asked (no without a terminal).
ssh_passwords_on() { [ "$(sshd -T 2>/dev/null | awk '/^passwordauthentication /{print $2}')" = yes ]; }
# This login came in with a key: sshd logged it against this client's port.
login_used_key() {
  local port; port=$(awk '{print $2}' <<<"${SSH_CLIENT:-}")
  [ -n "$port" ] && grep -q "Accepted publickey for root from .* port $port " \
    < <(journalctl -q --no-pager -u ssh -u sshd --since "-7 days" 2>/dev/null)
}
ssh_key_only() {
  printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\nPermitRootLogin prohibit-password\n' \
    > /etc/ssh/sshd_config.d/01-nebula-key-only.conf
  if sshd -t 2>/dev/null; then
    systemctl reload ssh >/dev/null 2>&1 || systemctl reload sshd >/dev/null 2>&1 || true
    ok "SSH takes keys only (passwords are off)"
  else
    rm -f /etc/ssh/sshd_config.d/01-nebula-key-only.conf
    warn "sshd rejected the key-only setting. SSH is unchanged"
  fi
}
# A new key for root: installed, shown once, its private half then deleted.
# Returns non-zero unless the operator confirmed saving it.
hand_over_ssh_key() {
  local dir saved=""
  dir=$(mktemp -d); ssh-keygen -q -t ed25519 -N '' -C "nebula-admin@$(hostname)" -f "$dir/key"
  install -d -m 0700 /root/.ssh
  cat "$dir/key.pub" >> /root/.ssh/authorized_keys; chmod 0600 /root/.ssh/authorized_keys
  cat <<EOF

${yellow}${bold}Your SSH key for this server.${reset}
Save everything between the lines as a file (for example ~/.ssh/nebula_admin)
on your own computer, and keep a second copy in a password manager. Log in with:
  ssh -i ~/.ssh/nebula_admin root@<this server>
-----
$(cat "$dir/key")
-----
EOF
  read -rp "Type 'saved' once it is stored, and you have logged in with it from another window: " saved
  shred -u "$dir/key" 2>/dev/null || rm -f "$dir/key"; rm -rf "$dir"
  [ "$saved" = saved ]
}
if ssh_passwords_on; then
  if [ -z "${NEBULA_SSH_KEY_ONLY:-}" ] && [ -t 0 ]; then
    echo "SSH on this server accepts passwords. Key-only login is safer. You keep a key file instead."
    read -rp "Turn SSH password login off? [y/N]: " ssh_answer
    [[ $ssh_answer =~ ^[Yy] ]] && NEBULA_SSH_KEY_ONLY=yes || NEBULA_SSH_KEY_ONLY=no
  fi
  NEBULA_SSH_KEY_ONLY=${NEBULA_SSH_KEY_ONLY:-no}
  if [ "$NEBULA_SSH_KEY_ONLY" = yes ]; then
    if login_used_key; then
      ssh_key_only
    elif [ -t 0 ] && hand_over_ssh_key; then
      ssh_key_only
    else
      NEBULA_SSH_KEY_ONLY=no
      warn "SSH passwords stay on: this login did not use a key and no new key was confirmed saved"
    fi
  else
    warn "SSH accepts passwords (your choice; fail2ban blocks repeated guesses). NEBULA_SSH_KEY_ONLY=yes turns them off"
  fi
  remember NEBULA_SSH_KEY_ONLY "$NEBULA_SSH_KEY_ONLY"
fi
printf 'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\n' > /etc/apt/apt.conf.d/20auto-upgrades
if [ -z "$(swapon --show --noheadings)" ] && [ "$(awk '/MemTotal/{print $2}' /proc/meminfo)" -lt 4194304 ] \
  && [ "$(df --output=avail -k / | tail -1)" -gt 6291456 ]; then
  fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi
if [ -z "$JOIN_URL" ]; then
  if ! command -v docker >/dev/null || ! docker compose version >/dev/null 2>&1; then
    # The distribution's own signed packages: its mirrors answer where
    # Docker's download site may not, and get.docker.com was the one
    # download run unverified.
    apt-get -qq install -y docker.io docker-compose-v2 >$WORK/get-docker.log 2>&1 \
      || die "Docker install failed (see $WORK/get-docker.log); install Docker Engine with the compose plugin, then rerun"
  fi
  systemctl enable --now docker >/dev/null 2>&1
  ok "$(docker --version)"
else
  ok "packages"
fi

# --- Configuration and secrets (generated once, never replaced) -------------

getent group nebula-secrets >/dev/null || groupadd --gid 9443 nebula-secrets
install -d -o root -g nebula-secrets -m 0750 $SECRETS
if [ -n "$JOIN_URL" ]; then
  [ -f $SECRETS/wireguard_server_private_key ] || (umask 077; wg genkey > $SECRETS/wireguard_server_private_key)
  chown root:nebula-secrets $SECRETS/*; chmod 0640 $SECRETS/*
else
step "Configuration"
rand() { openssl rand -hex 24; }
if [ ! -f $ETC/compose.env ]; then
  umask 077
  cat > $ETC/compose.env <<EOF
POSTGRES_DB=nebula
POSTGRES_SUPERUSER=postgres
POSTGRES_SUPERUSER_PASSWORD=$(rand)
NEBULA_DB_APP_USER=nebula_app
NEBULA_DB_APP_PASSWORD=$(rand)
NEBULA_DB_MIGRATOR_USER=nebula_migrator
NEBULA_DB_MIGRATOR_PASSWORD=$(rand)
NEBULA_REDIS_PASSWORD=$(rand)
NEBULA_JWT_KEY_ID=jwt-$(date +%Y-%m)
NEBULA_TOKEN_KEY_VERSION=1
NEBULA_MFA_KEY_VERSION=1
NEBULA_XRAY_KEY_VERSION=1
EOF
  umask 022
fi
# Settings that follow the answers above are rewritten on every run.
setenv() { sed -i "/^$1=/d" $ETC/compose.env; printf '%s=%s\n' "$1" "$2" >> $ETC/compose.env; }
setenv NEBULA_API_PUBLIC_URL "https://$APIHOST$WEB"
setenv NEBULA_ADMIN_PUBLIC_URL "https://$PANEL$WEB"
setenv NEBULA_ALLOWED_ORIGINS "https://$PANEL$WEB"
setenv NEBULA_PUBLIC_IP "$PUBLIC_IP"
# 443 first; the old ports stay open and listed for apps that know them.
routes="https://$APIHOST:8444,https://$NEBULA_DOMAIN:8445"
[ -n "$WEB" ] || routes="https://$APIHOST,https://$NEBULA_DOMAIN,$routes"
# Set once: a rerun or a restore keeps the list the apps already learned
# (an administrator may have added a CDN address to it).
# Written every run, the same value, so the file stays the same on a rerun.
envval() { sed -n "s/^$1=//p" $ETC/compose.env | tail -1; }
was=$(envval NEBULA_API_ROUTES)
setenv NEBULA_API_ROUTES "${was:-$routes}"
# The CDN name joins the names the API serves the route on and the routes
# apps learn; one an administrator listed already stays where it is.
# Written every run (setenv moves a line to the end), so a rerun leaves the
# file as it was.
if [ -n "$CDN" ]; then
  was=$(envval NEBULA_CDN_HOST)
  [[ ",$was," == *",$CDN,"* ]] || was=${was:+$was,}$CDN
  setenv NEBULA_CDN_HOST "$was"
  was=$(envval NEBULA_API_ROUTES)
  [[ ",$was," == *",https://$CDN,"* ]] || was="$was,https://$CDN"
  setenv NEBULA_API_ROUTES "$was"
fi
# Any other CDN, Cloudflare's ECH and which route apps try first:
# given here they go to compose.env; the panel's CDN page (Server health)
# changes them later and its values win once saved. Each points at this
# server's TLS site (port NEBULA_CDN_ORIGIN_PORT); the panel shows how.
names_ok() { [[ $1 =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}(,([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,})*$ ]]; }
if [ -n "${NEBULA_OTHER_CDN_HOSTS+given}" ]; then
  value=${NEBULA_OTHER_CDN_HOSTS,,}; value=${value// /}
  [ -z "$value" ] || names_ok "$value" || die "NEBULA_OTHER_CDN_HOSTS: comma-separated domain names, not '$NEBULA_OTHER_CDN_HOSTS'"
  setenv NEBULA_OTHER_CDN_HOSTS "$value"
fi
if [ -n "${NEBULA_ROUTE_ORDER:-}" ]; then
  [[ $NEBULA_ROUTE_ORDER =~ ^(direct|cdn)$ ]] || die "NEBULA_ROUTE_ORDER: direct or cdn, not '$NEBULA_ROUTE_ORDER'"
  setenv NEBULA_ROUTE_ORDER "$NEBULA_ROUTE_ORDER"
fi
if [ -n "${NEBULA_CDN_ECH+given}" ]; then
  [[ $NEBULA_CDN_ECH =~ ^[A-Za-z0-9+/=._:-]*$ ]] || die "NEBULA_CDN_ECH: an echConfigList (name+dns server, or base64)"
  setenv NEBULA_CDN_ECH "$NEBULA_CDN_ECH"
fi
# Where Cloudflare sends the CDN names' gRPC: the inbound's own port.
grpc=$( { [ -f $ETC/agent.env ] && sed -n 's/^NEBULA_XRAY_GRPC_PORT=//p' $ETC/agent.env | tail -1; } || true)
setenv NEBULA_CDN_GRPC_PORT "${grpc:-8447}"
# The domain account mail comes from, whose DMARC record the deployment
# needs; none when mail is off.
if [ "$NEBULA_EMAIL_MODE" = skip ]; then
  sed -i '/^NEBULA_MAIL_DOMAIN=/d' $ETC/compose.env
else
  mail=${NEBULA_EMAIL_FROM##*@}; setenv NEBULA_MAIL_DOMAIN "${mail%%>*}"
fi
# Whether new servers get a DNS tunnel of their own (NEBULA_DNS_TUNNEL).
NEBULA_DNS_TUNNEL=${NEBULA_DNS_TUNNEL:-$(sed -n 's/^NEBULA_DNS_TUNNEL=//p' "$STATE" 2>/dev/null | tail -1 || true)}
NEBULA_DNS_TUNNEL=${NEBULA_DNS_TUNNEL:-on}
case "$NEBULA_DNS_TUNNEL" in on|off) ;; *) die "NEBULA_DNS_TUNNEL is on or off, not '$NEBULA_DNS_TUNNEL'" ;; esac
remember NEBULA_DNS_TUNNEL "$NEBULA_DNS_TUNNEL"
setenv NEBULA_NEW_SERVER_DNS_TUNNEL "$([ "$NEBULA_DNS_TUNNEL" = on ] && echo true || echo false)"
# Whether each server's traffic per day is kept (NEBULA_DAILY_TRAFFIC).
NEBULA_DAILY_TRAFFIC=${NEBULA_DAILY_TRAFFIC:-$(sed -n 's/^NEBULA_DAILY_TRAFFIC=//p' "$STATE" 2>/dev/null | tail -1 || true)}
NEBULA_DAILY_TRAFFIC=${NEBULA_DAILY_TRAFFIC:-off}
case "$NEBULA_DAILY_TRAFFIC" in on|off) ;; *) die "NEBULA_DAILY_TRAFFIC is on or off, not '$NEBULA_DAILY_TRAFFIC'" ;; esac
remember NEBULA_DAILY_TRAFFIC "$NEBULA_DAILY_TRAFFIC"
setenv NEBULA_DAILY_TRAFFIC "$NEBULA_DAILY_TRAFFIC"
# What relay servers report in with (docs/runbooks/relay.md): made once and
# kept, so relays already reporting keep working. Each relay's agent is given
# it when the control plane sets the relay up.
was=$(envval NEBULA_RELAY_REPORT_TOKEN)
setenv NEBULA_RELAY_REPORT_TOKEN "${was:-$(openssl rand -hex 32)}"
setenv NEBULA_EMAIL_FROM "$NEBULA_EMAIL_FROM"
# The resolver image the bundle loaded, by the name it was saved under.
[ -z "$BUNDLE" ] || setenv NEBULA_DNS_IMAGE adguard/adguardhome:nebula-bundle
# The tunnels' DNS address, which each server's agent redirects to its own
# resolver; the API hands it out only where that resolver answers. A value
# already here (even empty) is kept.
if grep -q '^NEBULA_XRAY_CLIENT_DNS=' $ETC/compose.env; then
  setenv NEBULA_XRAY_CLIENT_DNS "$(sed -n 's/^NEBULA_XRAY_CLIENT_DNS=//p' $ETC/compose.env | tail -1)"
else
  setenv NEBULA_XRAY_CLIENT_DNS 198.18.0.53
fi
# What the apps call this server; every install was "Nebula" before. A name
# an administrator chose stays.
was=$(envval NEBULA_DEPLOYMENT_NAME)
[ -n "$was" ] && [ "$was" != Nebula ] || was=$NEBULA_DOMAIN
setenv NEBULA_DEPLOYMENT_NAME "$was"
case $NEBULA_EMAIL_MODE in
  resend) setenv NEBULA_EMAIL_PROVIDER resend ;;
  smtp) setenv NEBULA_EMAIL_PROVIDER smtp; setenv NEBULA_SMTP_HOST "$NEBULA_SMTP_HOST"
        setenv NEBULA_SMTP_PORT "$NEBULA_SMTP_PORT"; setenv NEBULA_SMTP_USERNAME "$NEBULA_SMTP_USERNAME"
        # 465 speaks TLS from the first byte; the others upgrade with STARTTLS.
        setenv NEBULA_SMTP_STARTTLS "$([ "$NEBULA_SMTP_PORT" = 465 ] && echo false || echo true)"
        setenv NEBULA_SMTP_IMPLICIT_TLS "$([ "$NEBULA_SMTP_PORT" = 465 ] && echo true || echo false)" ;;
  # The worker needs a provider; this one is unroutable, so mail waits in the
  # outbox until email is configured.
  *) setenv NEBULA_EMAIL_PROVIDER smtp; setenv NEBULA_SMTP_HOST unset.invalid ;;
esac
chmod 0640 $ETC/compose.env
[ -n "${NEBULA_SMTP_PASSWORD:-}" ] && printf '%s' "$NEBULA_SMTP_PASSWORD" > $SECRETS/smtp_password
[ -n "${NEBULA_RESEND_API_KEY:-}" ] && printf '%s' "$NEBULA_RESEND_API_KEY" > $SECRETS/resend_api_key
[ -n "${NEBULA_CLOUDFLARE_DNS_TOKEN:-}" ] && printf '%s' "$NEBULA_CLOUDFLARE_DNS_TOKEN" > $SECRETS/cloudflare_dns_token
touch $SECRETS/smtp_password $SECRETS/resend_api_key $SECRETS/cloudflare_dns_token
[ -n "${NEBULA_BACKUP_B2_KEY_ID:-}" ] && (umask 077; printf '%s' "$NEBULA_BACKUP_B2_KEY_ID" > $SECRETS/b2_key_id)
[ -n "${NEBULA_BACKUP_B2_APPLICATION_KEY:-}" ] && (umask 077; printf '%s' "$NEBULA_BACKUP_B2_APPLICATION_KEY" > $SECRETS/b2_application_key)
ok "$ETC/compose.env"

# --- Images ------------------------------------------------------------------

step "Building the images (a few minutes the first time)"
# docker build rather than compose build: only it can give the build the
# host's network, which a proxy on 127.0.0.1 needs.
build() {
  local tag=$1 context=$2; shift 2
  docker build -q --network host -t "$tag" \
    ${NEBULA_INSTALL_PROXY:+--build-arg HTTP_PROXY=$NEBULA_INSTALL_PROXY --build-arg HTTPS_PROXY=$NEBULA_INSTALL_PROXY} \
    "$@" "$context" >$WORK/nebula-build.log 2>&1 || { tail -n 30 $WORK/nebula-build.log; die "building $tag failed"; }
}
# What the images were made from, and which images those are. Settings are not
# in them, so --configure (a protocol changed in the admin panel) keeps images
# whose code is unchanged: building asks the image registry even when nothing
# changed, which fails while it is out of reach, and always on a server
# installed from the offline bundle.
IMAGES_STAMP=/var/lib/nebula/images.stamp
images_stamp() {
  { for dir in services/api services/worker apps/admin; do
      tar -C "$REPO/$dir" --exclude=node_modules --exclude=.next --exclude=.venv --exclude=__pycache__ \
        --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -cf - .
    done
    echo "https://$PANEL$WEB"
    docker image inspect -f '{{.Id}}' $PROJECT-api $PROJECT-worker $PROJECT-admin || true
  } 2>/dev/null | sha256sum | cut -d' ' -f1
}
IMAGES_DONE=${BUNDLE:+loaded}; IMAGES_DONE=${IMAGES_DONE:-built}
if [ -n "$CONFIGURE" ] && [ -z "$BUNDLE" ] && [ -f $IMAGES_STAMP ] && [ "$(cat $IMAGES_STAMP)" = "$(images_stamp)" ]; then
  IMAGES_DONE="kept, their code has not changed"
elif [ -n "$BUNDLE" ]; then
  # Built by the release, with every third-party image the stack runs.
  docker load -q -i $PAYLOAD/images.tar >/dev/null || die "loading the bundle's images failed"
else
  build $PROJECT-api "$REPO/services/api"
  build $PROJECT-worker "$REPO/services/worker"
  build $PROJECT-admin "$REPO/apps/admin" --build-arg NEBULA_API_INTERNAL_URL=http://api:8000 \
    --build-arg NEBULA_ADMIN_ORIGIN="https://$PANEL$WEB"
fi
for alias in migrate usage prune; do docker tag $PROJECT-api $PROJECT-$alias; done
mkdir -p /var/lib/nebula; images_stamp > $IMAGES_STAMP
ok "images $IMAGES_DONE"

keygen() { docker run --rm --user 0 --entrypoint nebula-api -v $SECRETS:/out $PROJECT-api "$@" >/dev/null; }
[ -f $SECRETS/jwt_private_key ] || keygen generate-jwt-signing-key --private-key-out /out/jwt_private_key --public-key-out /out/jwt_public_key
[ -f $SECRETS/token_pepper ] || keygen generate-symmetric-key --purpose token-pepper --out /out/token_pepper
[ -f $SECRETS/mfa_encryption_key ] || keygen generate-symmetric-key --purpose mfa-encryption --out /out/mfa_encryption_key
[ -f $SECRETS/xray_encryption_key ] || keygen generate-symmetric-key --purpose xray-encryption --out /out/xray_encryption_key
[ -f $SECRETS/settings_encryption_key ] || keygen generate-symmetric-key --purpose settings-encryption --out /out/settings_encryption_key
[ -f $SECRETS/wireguard_server_private_key ] || (umask 077; wg genkey > $SECRETS/wireguard_server_private_key)
chown root:nebula-secrets $SECRETS/*; chmod 0640 $SECRETS/*
ok "keys in $SECRETS"

if [ -n "$RESTORE_DIR" ]; then
  step "Restoring the database and state"
  # Before the API's first start, so it finds its identity rather than
  # generating a new one, and before migrate, which then has nothing to do.
  volume=$(compose config --format json | python3 -c 'import json,sys; print(json.load(sys.stdin)["volumes"]["nebula-state"]["name"])')
  docker volume create "$volume" >/dev/null
  docker run --rm -i --user 0 --entrypoint tar -v "$volume:/state" $PROJECT-api -C /state -xf - < "$RESTORE_DIR/state.tar"
  compose up -d --no-build --wait postgres >/dev/null 2>&1 || die "the database did not start"
  compose exec -T postgres sh -c 'psql -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' \
    < "$RESTORE_DIR/postgres/postgres.sql" >/dev/null || die "loading the database dump failed"
  ok "database and installation identity restored"
fi

step "Starting the panel and the API"
# The tunnels' resolver (infrastructure/adguard/README.md). Once written the
# config is this server's own: AdGuard Home rewrites it.
ADGUARD_NEW=""
if [ ! -f $ETC/adguard/conf/AdGuardHome.yaml ]; then
  install -d -m 700 $ETC/adguard/conf /var/lib/nebula/adguard/work
  install -m 600 "$REPO/infrastructure/adguard/AdGuardHome.yaml" $ETC/adguard/conf/
  ADGUARD_NEW=1
fi
# IPv6 answers only where this server reaches IPv6 (reaches_ipv6), checked
# again on every run.
want=$(reaches_ipv6 && echo false || echo true)
if ! grep -qE "^ *aaaa_disabled: $want\$" $ETC/adguard/conf/AdGuardHome.yaml; then
  sed -i -E "s/^( *aaaa_disabled:).*/\1 $want/" $ETC/adguard/conf/AdGuardHome.yaml
  ADGUARD_NEW=1
fi
compose up -d --no-build --wait --wait-timeout 300 >$WORK/nebula-up.log 2>&1 || {
  tail -n 20 $WORK/nebula-up.log; compose logs --tail 30 api
  if grep -qE "port is already allocated|address already in use" $WORK/nebula-up.log; then
    # Some Docker versions keep such a container without its port, and the
    # next run then started it like that: healthy, and reached by nobody.
    compose rm -sf api admin dns >/dev/null 2>&1
    die "another program uses a port Nebula needs (named above). Stop it, then run ./install.sh again"
  fi
  die "the stack did not become healthy"; }
[ -z "$ADGUARD_NEW" ] || compose restart dns >/dev/null 2>&1
# The worker reads the mail credential when it starts, and a changed key file
# alone does not make compose recreate it.
compose restart worker >/dev/null 2>&1
ok "database, API, worker and panel are running"
fi

# --- Certificate and web server ---------------------------------------------

step "DNS"
resolve() {
  # Short: DoH can hang where it is filtered (Iran), and getent follows.
  { fetch --retry 0 -m 8 -H 'accept: application/dns-json' "https://cloudflare-dns.com/dns-query?name=$1&type=A" 2>/dev/null \
      | grep -oE '"data":"[0-9.]+"' | tail -1 | cut -d'"' -f4; } || true
}
dns_ok() {
  local h ip
  for h in "${NAMES[@]}"; do
    ip=$(resolve "$h"); [ -n "$ip" ] || ip=$(getent ahostsv4 "$h" | awk 'NR==1{print $1}')
    [ "$ip" = "$PUBLIC_IP" ] || { echo "  $h -> ${ip:-nothing} (needs $PUBLIC_IP)"; return 1; }
  done
}
# With a Cloudflare token (this folder's, or one saved in the admin panel)
# the control plane makes the records itself (docs/runbooks/dns-records.md);
# whatever it cannot, the loop below asks for. Every run: it changes only
# what is wrong, and also makes the CDN names' rules and the mail domain's
# DMARC record. A name it just made can take a minute to show in the public
# DNS, so the wait below decides, not its answer. Exit 2: no token at all.
if [ -z "$JOIN_URL" ]; then
  made=0; compose exec -T api nebula-api dns-records --apply || made=$?
  if [ "$made" != 2 ]; then
    for _ in $(seq 1 12); do dns_ok >/dev/null && break; sleep 5; done
  fi
fi
# A joining server asks the control plane for its own name with its join
# token; that works when the control plane has a Cloudflare token and the
# name is the one Add server gave. Otherwise the loop below asks as before.
if [ -n "$JOIN_URL" ] && [ -n "$JOIN_TOKEN" ] && ! dns_ok >/dev/null; then
  body=$(python3 -c 'import json, sys; print(json.dumps({"token": sys.argv[1], "name": sys.argv[2]}))' \
    "$JOIN_TOKEN" "$NEBULA_DOMAIN")
  if fetch --retry 0 -m 60 -H 'content-type: application/json' --data-binary @- \
      "$JOIN_URL/v1/nodes/dns-record" <<<"$body" >/dev/null 2>&1; then
    ok "the main server made $NEBULA_DOMAIN -> $PUBLIC_IP"
    for _ in $(seq 1 12); do dns_ok >/dev/null && break; sleep 5; done
  fi
fi
until dns_ok; do
  cat <<EOF
Create these DNS records at your DNS provider (proxy/CDN off, "DNS only"):
  A  $NEBULA_DOMAIN     $PUBLIC_IP
EOF
  [ -n "$JOIN_URL" ] || echo "  A  *.$NEBULA_DOMAIN   $PUBLIC_IP"
  # Only a new certificate needs every name; a server that has one (a rerun,
  # a restore, names behind a CDN) goes on and says what is missing.
  if [ -f "$CERT/fullchain.pem" ] && [ ! -t 0 ]; then
    warn "not every name points here. Keeping the certificate this server already has"
    break
  fi
  [ -t 0 ] || die "DNS is not ready"
  read -rp "Press Enter once they are saved (it can take a few minutes), or type skip: " answer
  [ "$answer" = skip ] && break
done
! dns_ok >/dev/null || ok "names point at $PUBLIC_IP"

step "Certificate"
# The certificate's check arrives on port 80. The firewall step below opens
# it too, but a server whose firewall is already on (a reinstall after
# --uninstall) would refuse the check before getting there.
ufw allow 80/tcp comment nebula >/dev/null 2>&1 || true
install -d /var/www/nebula-acme /etc/nginx/snippets
# Who may open the admin panel and the admin API: NEBULA_ADMIN_ALLOW, addresses
# or ranges separated by commas; "any" (the default) is everyone. Saved like
# the other answers, so set NEBULA_ADMIN_ALLOW=any to open it again.
ADMIN_ALLOW=${NEBULA_ADMIN_ALLOW:-any}
admin_allow=$(python3 -c '
import ipaddress, sys
v = sys.argv[1].strip()
if v != "any":
    nets = [ipaddress.ip_network(x.strip(), strict=False) for x in v.split(",") if x.strip()]
    assert nets
    for n in nets:
        print(f"allow {n};")
    print("deny all;")' "$ADMIN_ALLOW" 2>/dev/null) \
  || die "NEBULA_ADMIN_ALLOW must be any, or addresses and ranges separated by commas"
printf '# From NEBULA_ADMIN_ALLOW=%s (install.sh).\n%s\n' "$ADMIN_ALLOW" "$admin_allow" > /etc/nginx/snippets/nebula-admin-allow.conf
remember NEBULA_ADMIN_ALLOW "$ADMIN_ALLOW"
rm -f /etc/nginx/sites-enabled/default
# Names a censor's scanner cannot predict: every install used the same
# paths, gRPC service name and Hysteria2 decoy. A new install picks its own;
# one that already has agent.env keeps what its clients already use.
envget() { [ -f $ETC/agent.env ] && sed -n "s/^$1=//p" $ETC/agent.env | tail -1; return 0; }
# WireGuard's address range. A server that has one keeps it (its wg-quick file first,
# then agent.env); a new one takes NEBULA_WG_CLIENT_POOL, or a /20 (4094
# devices). The server's address is the range's first one.
WG_ADDR=
# Under pipefail a missing file would end the install here.
[ ! -f "/etc/wireguard/$WGIF.conf" ] || WG_ADDR=$(sed -n 's/^Address *= *//p' "/etc/wireguard/$WGIF.conf" | head -1)
[ -n "$WG_ADDR" ] || WG_ADDR=$(envget NEBULA_WG_SERVER_ADDRESS)
if [ -z "$WG_ADDR" ]; then
  WG_ADDR=$(python3 -c 'import ipaddress,sys; n=ipaddress.ip_network(sys.argv[1]); assert n.version == 4 and n.is_private and n.prefixlen <= 29; print(f"{next(n.hosts())}/{n.prefixlen}")' \
    "${NEBULA_WG_CLIENT_POOL:-10.77.0.0/20}" 2>/dev/null) || die "NEBULA_WG_CLIENT_POOL must be a private IPv4 range like 10.77.0.0/20"
fi
WG_POOL=$(python3 -c 'import ipaddress,sys; print(ipaddress.ip_interface(sys.argv[1]).network)' "$WG_ADDR")
if [ -f $ETC/agent.env ]; then
  XHTTP_PATH=$(envget NEBULA_XRAY_XHTTP_PATH); XHTTP_PATH=${XHTTP_PATH:-/xhttp}
  WS_PATH=$(envget NEBULA_XRAY_WS_PATH); WS_PATH=${WS_PATH:-/ws}
  GRPC_NAME=$(envget NEBULA_XRAY_GRPC_SERVICE_NAME); GRPC_NAME=${GRPC_NAME:-grpc}
  VMESS_WS_PATH=$(envget NEBULA_XRAY_VMESS_WS_PATH); VMESS_WS_PATH=${VMESS_WS_PATH:-/vw}
else
  XHTTP_PATH=/$(openssl rand -hex 6); WS_PATH=/$(openssl rand -hex 6)
  GRPC_NAME=s$(openssl rand -hex 5); VMESS_WS_PATH=/$(openssl rand -hex 6)
fi
sed -e "s/panel.example.com/$PANEL/g" -e "s/api.example.com/$APIHOST/g" -e "s/vpn.example.com/$NEBULA_DOMAIN/g" \
  "$REPO/infrastructure/nginx/nebula-8444.conf" > /etc/nginx/sites-available/nebula
# A joined server serves no panel or API: its site is the port-80 block alone.
[ -n "$JOIN_URL" ] && awk '/^server \{/{n++} n<=1' /etc/nginx/sites-available/nebula \
  | sed "s/server_name .*;/server_name $NEBULA_DOMAIN;/" > $WORK/nebula-site && mv $WORK/nebula-site /etc/nginx/sites-available/nebula
if [ ! -f $CERT/fullchain.pem ]; then
  # Only the port-80 block until the certificate exists: nginx refuses to load
  # a server block whose certificate file is missing.
  awk '/^server \{/{n++} n<=1' /etc/nginx/sites-available/nebula > /etc/nginx/sites-available/nebula-acme
  ln -sf /etc/nginx/sites-available/nebula-acme /etc/nginx/sites-enabled/nebula
  nginx -t >/dev/null 2>&1 && nginx_up
  domains=(); for h in "${NAMES[@]}"; do domains+=(-d "$h"); done
  certbot certonly --webroot -w /var/www/nebula-acme --cert-name "$CERTNAME" "${domains[@]}" \
    --email "$NEBULA_ADMIN_EMAIL" --agree-tos --no-eff-email --non-interactive -q \
    || die "the certificate could not be issued. Port 80 must be reachable from the internet, and the
       DNS records above must point here. (A domain filtered in the server's own country cannot pass.)"
  rm -f /etc/nginx/sites-available/nebula-acme
fi
# The CDN name on the same certificate, as its own step: its check comes
# through Cloudflare, and a zone that will not pass it yet must not stop the
# rest. Cloudflare checks this certificate for that name (the rule the
# control plane makes), so the route waits for it.
if [ -n "$CDN" ] && ! grep -qx "DNS:$CDN" \
    < <(openssl x509 -in $CERT/fullchain.pem -noout -ext subjectAltName 2>/dev/null | tr ', ' '\n\n'); then
  domains=(); for h in "${NAMES[@]}" "$CDN"; do domains+=(-d "$h"); done
  certbot certonly --webroot -w /var/www/nebula-acme --cert-name "$CERTNAME" "${domains[@]}" --expand \
    --email "$NEBULA_ADMIN_EMAIL" --agree-tos --no-eff-email --non-interactive -q \
    && ok "certificate covers $CDN" \
    || warn "the certificate does not cover $CDN yet, so the CDN route will not work; rerun ./install.sh in a few minutes"
fi
ln -sf /etc/nginx/sites-available/nebula /etc/nginx/sites-enabled/nebula
cp "$REPO/infrastructure/nginx/nebula-ratelimit.conf" /etc/nginx/conf.d/
cp "$REPO/infrastructure/nginx/cloudflare-real-ip.conf" /etc/nginx/snippets/
sed -e "s/vpn.example.com/$NEBULA_DOMAIN/g" -e "s#live/$NEBULA_DOMAIN/#live/$CERTNAME/#g" -e "s/ cdn.example.com/${CDN:+ $CDN}/" \
  -e "s#location /xhttp {#location $XHTTP_PATH {#" -e "s#location /ws {#location $WS_PATH {#" -e "s#location /grpc/ {#location /$GRPC_NAME/ {#" \
  "$REPO/infrastructure/nginx/xray-8445.conf" > /etc/nginx/conf.d/xray-8445.conf
# The TLS sites in the files after $1 also on port $1; nginx chooses between
# them by the name asked for. 8445 stays: the CDN route and relays use it.
also_listen() {
  local port=$1 file; shift
  for file; do
    grep -q "listen $port ssl" "$file" \
      || sed -i -E "s/^( *)listen (\[::\]:)?(8444|8445) ssl http2;/&\n\1listen \2$port ssl http2;/" "$file"
  done
}
[ -n "$WEB" ] || also_listen 443 /etc/nginx/sites-available/nebula /etc/nginx/conf.d/xray-8445.conf
also_listen "$XPORT" /etc/nginx/conf.d/xray-8445.conf
tls_key_exchange
nginx -t >/dev/null 2>&1 || { nginx -t; die "nginx rejected the configuration"; }
systemctl enable -q nginx; nginx_up
ok "certificate for ${NAMES[*]}"

# --- VPN engines and agent ----------------------------------------------------

step "VPN engines"
network_wait
system_user nebula-agent
system_user nebula-xray
usermod -aG nebula-secrets nebula-agent; usermod -aG nebula-agent nebula-xray
install -d -o nebula-agent -g nebula-agent -m 0700 /var/lib/nebula/wireguard
# The health check (root, no capabilities but reading) leaves its security
# findings here for the control plane; the agent leaves the panel's traffic
# limit. Setgid: new files keep the agent's group.
install -d -o root -g nebula-agent -m 2770 /var/lib/nebula/alerts
# Protocol changes asked for in the admin panel: the agent leaves the
# request, nebula-configure (root) runs this installer with it and leaves the
# result (infrastructure/configure/apply-request.py).
install -d -o root -g nebula-agent -m 2770 /var/lib/nebula/configure
install -d -o nebula-agent -g nebula-agent -m 0750 /etc/nebula/xray
install -d -o nebula-agent -g root -m 2750 /etc/nebula/hysteria
# An engine that is running goes on with its old binary until it is restarted.
restart_running() { ! systemctl is-active -q "$1" || systemctl restart "$1"; }
# A rerun brings an older Xray up to the pinned one, never down: a server
# updated by hand to a newer release keeps it. install(1) replaces the file
# rather than writing into the running binary.
XRAY_HAVE=$(/usr/local/bin/xray version 2>/dev/null | awk 'NR==1{print $2}' || true)
if [ -z "$XRAY_HAVE" ] ||
  [ "$(printf '%s\n' "$XRAY_HAVE" "$XRAY_VERSION" | sort -V | head -1)" != "$XRAY_VERSION" ]; then
  zip=$([ $ARCH = amd64 ] && echo Xray-linux-64.zip || echo Xray-linux-arm64-v8a.zip)
  get $WORK/xray.zip "https://github.com/XTLS/Xray-core/releases/download/v$XRAY_VERSION/$zip"
  echo "${XRAY_SHA[$ARCH]}  $WORK/xray.zip" | sha256sum -c --quiet || die "Xray download failed its checksum"
  rm -rf $WORK/xray-new; unzip -oq $WORK/xray.zip xray -d $WORK/xray-new
  install -m 0755 $WORK/xray-new/xray /usr/local/bin/xray
  restart_running nebula-xray
fi
# Hysteria2 the same way. It prints "Version: v2.14.1".
HYSTERIA_HAVE=$(/usr/local/bin/hysteria version 2>/dev/null | awk '$1 == "Version:" {sub(/^v/, "", $2); print $2}' || true)
if [ -z "$HYSTERIA_HAVE" ] ||
  [ "$(printf '%s\n' "$HYSTERIA_HAVE" "$HYSTERIA_VERSION" | sort -V | head -1)" != "$HYSTERIA_VERSION" ]; then
  get $WORK/hysteria "https://github.com/apernet/hysteria/releases/download/app/v$HYSTERIA_VERSION/hysteria-linux-$ARCH"
  echo "${HYSTERIA_SHA[$ARCH]}  $WORK/hysteria" | sha256sum -c --quiet || die "Hysteria2 download failed its checksum"
  install -m 0755 $WORK/hysteria /usr/local/bin/hysteria
  restart_running nebula-hysteria
fi
# Xray and the agent read the certificate as themselves, not as root.
for u in nebula-xray nebula-agent; do
  setfacl -m u:$u:x /etc/letsencrypt/live /etc/letsencrypt/archive
  setfacl -R -m u:$u:rX -m d:u:$u:rX "/etc/letsencrypt/live/$CERTNAME" "/etc/letsencrypt/archive/$CERTNAME"
done
install -m 0644 "$REPO/infrastructure/polkit/49-nebula-xray-agent.rules" /etc/polkit-1/rules.d/
install -d -m 0755 /etc/letsencrypt/renewal-hooks/deploy
cat > /etc/letsencrypt/renewal-hooks/deploy/nebula.sh <<EOF
#!/bin/sh
# Xray and Hysteria2 read the certificate only when they start. A restart
# disconnects everyone, so only for theirs, not another site's on this server.
systemctl reload nginx
[ "\${RENEWED_LINEAGE:-$CERT}" != "$CERT" ] || systemctl restart nebula-xray nebula-hysteria
EOF
chmod 0755 /etc/letsencrypt/renewal-hooks/deploy/nebula.sh
if [ ! -f "/etc/wireguard/$WGIF.conf" ]; then
  umask 077
  printf '[Interface]\nAddress = %s\nListenPort = %s\nPostUp = wg set %%i private-key %s\n' \
    "$WG_ADDR" "$WGPORT" $SECRETS/wireguard_server_private_key > "/etc/wireguard/$WGIF.conf"
  umask 022
fi
# Ubuntu 26.04 confines wg with AppArmor to /etc/wireguard: without this it
# cannot read the server key (wg-quick fails with "fopen: Permission
# denied") or the configs the agent applies.
if [ -f /etc/apparmor.d/wg ]; then
  printf '%s\n' "# Nebula VPN (install.sh): the server key and the configs the agent applies." \
    "$SECRETS/wireguard_server_private_key r," "/var/lib/nebula/wireguard/{,**} r," > /etc/apparmor.d/local/wg
  apparmor_parser -r /etc/apparmor.d/wg 2>/dev/null || warn "could not reload the AppArmor profile for wg"
fi
systemctl enable --now "wg-quick@$WGIF" >/dev/null 2>&1
# A joined server's resolver for the tunnels, on 127.0.0.1:5354 like the
# control plane's. Resolvers named by address, asked in parallel: DNS over
# HTTPS, and plain DNS over TCP for networks that reset DNS over HTTPS
# (and TLS, QUIC) and forge plain UDP answers. No query log.
# NEBULA_DNS_UPSTREAMS (dnsproxy -u options) replaces the list.
DNS_UPSTREAMS_OLD='-u https://1.1.1.1/dns-query -u https://8.8.8.8/dns-query -u https://9.9.9.9/dns-query'
DNS_UPSTREAMS=${NEBULA_DNS_UPSTREAMS:-"$DNS_UPSTREAMS_OLD -u tcp://1.1.1.1:53 -u tcp://8.8.8.8:53"}
if [ -n "$JOIN_URL" ]; then
  if ! grep -q "$DNSPROXY_VERSION" <<<"$(/usr/local/bin/dnsproxy --version 2>/dev/null)"; then
    get $WORK/dnsproxy.tgz \
      "https://github.com/AdguardTeam/dnsproxy/releases/download/v$DNSPROXY_VERSION/dnsproxy-linux-$ARCH-v$DNSPROXY_VERSION.tar.gz"
    echo "${DNSPROXY_SHA[$ARCH]}  $WORK/dnsproxy.tgz" | sha256sum -c --quiet || die "dnsproxy download failed its checksum"
    # Its entries start with "./", so the whole archive rather than one name.
    tar -xzf $WORK/dnsproxy.tgz -C $WORK
    install -m 0755 "$WORK/linux-$ARCH/dnsproxy" /usr/local/bin/dnsproxy
  fi
  # Kept when present (the operator may list other upstreams there), unless
  # it is the old default or NEBULA_DNS_UPSTREAMS was given.
  if [ ! -f $ETC/dns.env ]; then
    echo "NEBULA_DNS_UPSTREAMS=$DNS_UPSTREAMS" > $ETC/dns.env
  elif [ -n "${NEBULA_DNS_UPSTREAMS:-}" ] || grep -qxF "NEBULA_DNS_UPSTREAMS=$DNS_UPSTREAMS_OLD" $ETC/dns.env; then
    sed -i "s|^NEBULA_DNS_UPSTREAMS=.*|NEBULA_DNS_UPSTREAMS=$DNS_UPSTREAMS|" $ETC/dns.env
  fi
  # WireGuard clients ask it too, at the tunnel's gateway (port 53 there is
  # redirected to it; see wireguard_dns). Their own DNS left this server in
  # plain text, which inside Iran is forged.
  grep -q '^NEBULA_DNS_WG=' $ETC/dns.env || echo "NEBULA_DNS_WG=--listen=${WG_ADDR%/*}" >> $ETC/dns.env
  # IPv6 answers only where this server reaches IPv6 (reaches_ipv6).
  sed -i '/^NEBULA_DNS_V6=/d' $ETC/dns.env
  reaches_ipv6 && echo "NEBULA_DNS_V6=" >> $ETC/dns.env || echo "NEBULA_DNS_V6=--ipv6-disabled" >> $ETC/dns.env
  install -m 0644 "$REPO/infrastructure/systemd/nebula-dns.service" /etc/systemd/system/
  systemctl daemon-reload; systemctl enable nebula-dns >/dev/null 2>&1; systemctl restart nebula-dns
fi
# The DNS tunnel's server (plan 10, docs/runbooks/dns-tunnel.md), on every
# server: it runs once the control plane gives this server tunnel names (the
# admin panel's Servers page, or NEBULA_COTTENDNS_DOMAINS here). Where it
# listens is decided here: port 53 on this server's own address when nothing
# else has it; else loopback behind whatever owns 53, which is left as it is.
COTTENDNS_DOMAIN=${NEBULA_COTTENDNS_DOMAINS:-$(sed -n 's/^NEBULA_COTTENDNS_DOMAINS=//p' "$STATE" 2>/dev/null | tail -1 || true)}
# A server set up before the answer was saved has it only in agent.env.
[ -n "$COTTENDNS_DOMAIN" ] || COTTENDNS_DOMAIN=$(envget NEBULA_COTTENDNS_DOMAINS)
if [ "$(cat /usr/local/lib/nebula-cottendns.version 2>/dev/null)" != "$COTTENDNS_VERSION" ]; then
  cname=CottenDns_Server_Linux_$([ $ARCH = amd64 ] && echo AMD64 || echo ARM64).tar.gz
  get $WORK/cottendns.tgz "https://github.com/WhiteDNS/CottenDNS/releases/download/v$COTTENDNS_VERSION/$cname"
  echo "${COTTENDNS_SHA[$ARCH]}  $WORK/cottendns.tgz" | sha256sum -c --quiet || die "CottenDNS download failed its checksum"
  rm -rf $WORK/cottendns-new; mkdir $WORK/cottendns-new; tar -xzf $WORK/cottendns.tgz -C $WORK/cottendns-new
  install -m 0755 $WORK/cottendns-new/CottenDns_Server_Linux_*_v"$COTTENDNS_VERSION" /usr/local/bin/cottendns-server
  # Its licences travel with the binary (THIRD_PARTY_NOTICES.md).
  install -d /usr/local/share/doc/nebula-cottendns
  cp $WORK/cottendns-new/*LICENSE* /usr/local/share/doc/nebula-cottendns/ 2>/dev/null || true
  install -d /usr/local/lib && echo "$COTTENDNS_VERSION" > /usr/local/lib/nebula-cottendns.version
  restart_running nebula-cottendns
fi
system_user nebula-cottendns
# setgid: the agent's config and key files take this folder's group, which CottenDNS reads.
install -d -o nebula-agent -g nebula-cottendns -m 2750 /etc/nebula/cottendns
install -m 0644 "$REPO/infrastructure/systemd/nebula-cottendns.service" /etc/systemd/system/
systemctl daemon-reload; systemctl enable nebula-cottendns >/dev/null 2>&1
# StormDNS and Soar beside it, and the router (docs/runbooks/dns-tunnel.md).
SARCH=$([ $ARCH = amd64 ] && echo AMD64 || echo ARM64)
if [ "$(cat /usr/local/lib/nebula-stormdns.version 2>/dev/null)" != "$STORMDNS_VERSION" ]; then
  get $WORK/StormDNS_Server_Linux_$SARCH.tar.gz "https://github.com/NullRoute1970/StormDNS/releases/download/v$STORMDNS_VERSION/StormDNS_Server_Linux_$SARCH.tar.gz"
  echo "${STORMDNS_SHA[$ARCH]}  $WORK/StormDNS_Server_Linux_$SARCH.tar.gz" | sha256sum -c --quiet || die "StormDNS download failed its checksum"
  rm -rf $WORK/stormdns-new; mkdir $WORK/stormdns-new; tar -xzf $WORK/StormDNS_Server_Linux_$SARCH.tar.gz -C $WORK/stormdns-new
  install -m 0755 $WORK/stormdns-new/StormDNS_Server_Linux_${SARCH}_v"$STORMDNS_VERSION" /usr/local/bin/stormdns-server
  echo "$STORMDNS_VERSION" > /usr/local/lib/nebula-stormdns.version
  restart_running nebula-stormdns
fi
if [ "$(cat /usr/local/lib/nebula-soar.version 2>/dev/null)" != "$SOAR_BRIDGE_VERSION" ]; then
  get $WORK/nebula-soar-linux-$ARCH "https://github.com/Parsabrg/nebula-vpn/releases/download/soar-bridge-v$SOAR_BRIDGE_VERSION/nebula-soar-linux-$ARCH"
  echo "${SOAR_BRIDGE_SHA[$ARCH]}  $WORK/nebula-soar-linux-$ARCH" | sha256sum -c --quiet || die "nebula-soar download failed its checksum"
  install -m 0755 $WORK/nebula-soar-linux-$ARCH /usr/local/bin/nebula-soar
  echo "$SOAR_BRIDGE_VERSION" > /usr/local/lib/nebula-soar.version
  restart_running nebula-soar
fi
if [ "$(cat /usr/local/lib/nebula-dnsrouter.version 2>/dev/null)" != "$COTTENROUTER_VERSION" ]; then
  get $WORK/cottenrouter-linux-$ARCH "https://github.com/TaJirax/CottenRouter/releases/download/v$COTTENROUTER_VERSION/cottenrouter-linux-$ARCH"
  echo "${COTTENROUTER_SHA[$ARCH]}  $WORK/cottenrouter-linux-$ARCH" | sha256sum -c --quiet || die "CottenRouter download failed its checksum"
  install -m 0755 $WORK/cottenrouter-linux-$ARCH /usr/local/bin/cottenrouter
  echo "$COTTENROUTER_VERSION" > /usr/local/lib/nebula-dnsrouter.version
  restart_running nebula-dnsrouter
fi
for engine in stormdns soar dnsrouter; do
  system_user nebula-$engine
  install -d -o nebula-agent -g nebula-$engine -m 2750 /etc/nebula/$engine
  install -m 0644 "$REPO/infrastructure/systemd/nebula-$engine.service" /etc/systemd/system/
done
systemctl daemon-reload; systemctl enable nebula-stormdns nebula-soar nebula-dnsrouter >/dev/null 2>&1
# Port 53's other users: systemd-resolved's stub (127.0.0.53/54; ss writes
# it 127.0.0.53%lo:53), this server's WireGuard resolver and the tunnel
# itself do not count.
# Nebula's own router (by its process, not its name: another CottenRouter is
# someone else's) does not count either.
ROUTER_PID=$(systemctl show -p MainPID --value nebula-dnsrouter 2>/dev/null || echo 0)
DNS_OTHERS=$( { ss -Hlnup 'sport = :53'; ss -Hlntp 'sport = :53'; } 2>/dev/null \
  | grep -vE '127\.0\.0\.5[34](%[^ :]*)?:53|"systemd-resolve"|cottendns' \
  | grep -v "pid=${ROUTER_PID:-0}," \
  | { if [ -n "${WG_ADDR:-}" ]; then grep -vF "${WG_ADDR%/*}:53"; else cat; fi; } || true)
OWN_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}')
# The engines always listen on loopback; the router takes port 53 when it is
# free. Else whatever owns 53 forwards the names (the runbook has the routes).
COTTENDNS_LISTEN=127.0.0.1:5310
if [ -z "$DNS_OTHERS" ] && [ -n "$OWN_IP" ]; then
  DNS_ROUTER_LISTEN="$OWN_IP:53"; DNS_TUNNEL_PORT=1
else
  DNS_ROUTER_LISTEN=""; DNS_TUNNEL_PORT=""
fi
# A server from before the router had CottenDNS itself on port 53: move it to
# loopback now and route its names, so it answers again before the control
# plane's next push renders the rest.
if [ -n "$DNS_ROUTER_LISTEN" ] && grep -q '^UDP_PORT = 53$' /etc/nebula/cottendns/server_config.toml 2>/dev/null; then
  sed -i -e 's/^UDP_HOST = .*/UDP_HOST = "127.0.0.1"/' -e 's/^UDP_PORT = .*/UDP_PORT = 5310/' /etc/nebula/cottendns/server_config.toml
  systemctl restart nebula-cottendns
  names=$(sed -n 's/^DOMAIN = //p' /etc/nebula/cottendns/server_config.toml)
  printf '{"listen_udp": "%s", "listen_tcp": "%s", "admin_listen": "", "unmatched_action": "drop", "allow_remote_backends": false, "routes": [{"name": "cottendns", "domains": %s, "backend": "127.0.0.1:5310", "tcp_backend": "127.0.0.1:5310"}]}\n' \
    "$DNS_ROUTER_LISTEN" "$DNS_ROUTER_LISTEN" "$names" > /etc/nebula/dnsrouter/config.json
  chown nebula-agent:nebula-dnsrouter /etc/nebula/dnsrouter/config.json; chmod 0640 /etc/nebula/dnsrouter/config.json
  systemctl restart nebula-dnsrouter
fi
ok "Xray $(/usr/local/bin/xray version | awk 'NR==1{print $2}'), Hysteria2, WireGuard"

step "Firewall"
# awk reads to the end: one that exits early SIGPIPEs sshd, and pipefail
# then ends the whole install.
# Every port sshd listens on, from its addresses: there can be several Port
# lines, or a port in ListenAddress alone. sshd -T can fail (exit 255 with no
# /run/sshd, e.g. socket-activated ssh); then the Port lines of its config
# decide, so a custom port stays open.
SSH_PORTS=$(sshd -T 2>/dev/null | awk '/^listenaddress /{sub(/.*:/, "", $2); print $2}' | sort -un || true)
[ -n "$SSH_PORTS" ] || SSH_PORTS=$(cat /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null \
  | awk 'tolower($1)=="port"{print $2}' | sort -un || true)
SSH_PORTS=${SSH_PORTS:-22}
for p in $SSH_PORTS; do ufw allow "$p/tcp" comment ssh >/dev/null; done
for p in 80/tcp 8445/tcp "$XPORT/tcp" 8447/tcp 8448/tcp 8449/tcp 8450/udp "$WGPORT/udp"; do ufw allow $p comment nebula >/dev/null; done
[ -n "$WEB" ] || { ufw allow 443/tcp comment nebula >/dev/null; ufw allow 443/udp comment nebula >/dev/null; }
[ -z "$DNS_TUNNEL_PORT" ] || { ufw allow 53/udp comment "nebula dns tunnel" >/dev/null; ufw allow 53/tcp comment "nebula dns tunnel" >/dev/null; }
if [ -n "$JOIN_URL" ]; then
  # The control plane reaches this agent over the internet; only it may.
  host=${JOIN_URL#https://}; host=${host%%[:/]*}
  CONTROL_IP=$(resolve "$host"); [ -n "$CONTROL_IP" ] || CONTROL_IP=$(getent ahostsv4 "$host" | awk 'NR==1{print $1}')
  [ -n "$CONTROL_IP" ] || die "could not find the address of $host"
  ufw allow from "$CONTROL_IP" to any port 9443 proto tcp comment "nebula agent, control plane" >/dev/null
else
  ufw allow 8444/tcp comment nebula >/dev/null
  ufw allow from 172.30.101.0/24 to any port 9443 proto tcp comment "nebula agent" >/dev/null
fi
# Tunnelled users connect out as nebula-xray; refuse it this host and private
# networks, above ufw's loopback accept (docs/runbooks/deployment.md).
if ! grep -q 'uid-owner nebula-xray' /etc/ufw/before.rules; then
  rules=""; for n in 127.0.0.0/8 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 169.254.0.0/16 172.16.0.0/12 192.0.0.0/24 192.168.0.0/16 198.18.0.0/15; do
    rules+="-A ufw-before-output -m owner --uid-owner nebula-xray -m conntrack --ctstate NEW -d $n -j REJECT\n"; done
  awk -v r="$rules" '/^-A ufw-before-output -o lo -j ACCEPT/{printf "%s", r} {print}' /etc/ufw/before.rules > $WORK/ufw-before && cat $WORK/ufw-before > /etc/ufw/before.rules
  rules=""; for n in ::1/128 fc00::/7 fe80::/10; do
    rules+="-A ufw6-before-output -m owner --uid-owner nebula-xray -m conntrack --ctstate NEW -d $n -j REJECT\n"; done
  awk -v r="$rules" '/^-A ufw6-before-output -o lo -j ACCEPT/{printf "%s", r} {print}' /etc/ufw/before6.rules > $WORK/ufw-before6 && cat $WORK/ufw-before6 > /etc/ufw/before6.rules
fi
# The one exception to the block above: Xray reaches this server's resolver.
if ! grep -q 'dport 5354' /etc/ufw/before.rules; then
  rules=""; for proto in udp tcp; do
    rules+="-A ufw-before-output -m owner --uid-owner nebula-xray -d 127.0.0.1/32 -p $proto --dport 5354 -j ACCEPT\n"; done
  awk -v r="$rules" '/uid-owner nebula-xray/ && !done { printf "%s", r; done = 1 } { print }' /etc/ufw/before.rules \
    > $WORK/ufw-before && cat $WORK/ufw-before > /etc/ufw/before.rules
fi
# The other: this machine's own DNS servers, port 53 only. Xray looks up the
# site REALITY borrows through them, and they are usually on a blocked address
# (Ubuntu's 127.0.0.53, a provider's private one). Tunnelled users still do not
# get there: Xray's own routing refuses them these ranges. Written again on
# every run, as the servers can change.
for family in 4 6; do
  file=/etc/ufw/before.rules chain=ufw-before-output
  [ $family = 4 ] || { file=/etc/ufw/before6.rules; chain=ufw6-before-output; }
  rules=""
  while read -r ns; do
    case $family$ns in 4*:* | 6*[!0-9a-fA-F:]* | 4*[!0-9.]*) continue ;; esac
    for proto in udp tcp; do
      rules+="-A $chain -m owner --uid-owner nebula-xray -d $ns -p $proto --dport 53 -m comment --comment nebula-own-dns -j ACCEPT\n"; done
  done < <(awk '$1 == "nameserver" {sub(/%.*/, "", $2); print $2}' /etc/resolv.conf | sort -u)
  awk -v r="$rules" '/nebula-own-dns/ { next } /uid-owner nebula-xray/ && !done { printf "%s", r; done = 1 } { print }' $file \
    > $WORK/ufw-dns && cat $WORK/ufw-dns > $file
done
# WireGuard clients reach the internet: forwarding, NAT on the outgoing
# interface and a ufw route. Without them a fresh server's WireGuard carried
# nothing (the first server was fixed by hand). Clients may not reach this
# host, private and Docker networks, the metadata service or each other --
# the same list the agent gives Xray and Hysteria2 (drivers/egress.py).
WAN=$(ip -4 route show default | awk '{for (i = 1; i < NF; i++) if ($i == "dev") d = $(i + 1)} END {print d}')
[ -n "$WAN" ] || die "no default route: cannot tell which interface WireGuard clients leave by"
wireguard_routing "$WAN" /etc/ufw/before.rules
# New installs hop; an existing server keeps what it has unless given
# NEBULA_XRAY_HYSTERIA_HOP_PORTS (a range such as 20000-50000, or empty for
# none) -- docs/runbooks/hysteria-port-hopping.md.
if [ -f $ETC/agent.env ]; then
  HOP=$(sed -n 's/^NEBULA_XRAY_HYSTERIA_HOP_PORTS=//p' $ETC/agent.env | tail -1)
  HYPORT=$(sed -n 's/^NEBULA_XRAY_HYSTERIA_PORT=//p' $ETC/agent.env | tail -1)
else
  # Off 443 with the rest where a relay on this server forwards it (8445).
  HOP=20000-50000 HYPORT=443; [ "$XPORT" = 443 ] || HYPORT=8450
fi
HOP=${NEBULA_XRAY_HYSTERIA_HOP_PORTS-$HOP}
# A port given for this run (the admin panel's protocols): the redirect below
# goes to it, not to the one it replaces.
HYPORT=${NEBULA_XRAY_HYSTERIA_PORT:-$HYPORT}
[[ -z $HOP || $HOP =~ ^[0-9]{4,5}-[0-9]{4,5}$ ]] \
  || die "NEBULA_XRAY_HYSTERIA_HOP_PORTS is a range such as 20000-50000, or empty for none"
# ponytail: IPv4 only. Written again each run, so a moved port follows.
nat_live_clear /etc/ufw/before.rules
cp /etc/ufw/before.rules $WORK/before.rules
drop_nat_blocks $WORK/before.rules nebula-hysteria-hop
[ -z "$HOP" ] || hysteria_hop "$WAN" $WORK/before.rules "$HOP" "${HYPORT:-8450}"
# Relays forward Hysteria2 to the protocol's usual port (8450); a server
# whose Hysteria2 is elsewhere answers there too.
[ -z "$HYPORT" ] || [ "$HYPORT" = 8450 ] || hysteria_hop "$WAN" $WORK/before.rules 8450 "$HYPORT"
# Only when they changed: a rerun leaves the file as it was.
hops() { awk '/^# nebula-hysteria-hop/,/^COMMIT/' "$1" | sort; }
[ "$(hops $WORK/before.rules)" = "$(hops /etc/ufw/before.rules)" ] || cat $WORK/before.rules > /etc/ufw/before.rules
[ -z "$JOIN_URL" ] || wireguard_dns "$WAN" /etc/ufw/before.rules "${WG_ADDR%/*}"
local_dns_redirect /etc/ufw/before.rules
printf 'net.ipv4.ip_forward=1\n' > /etc/sysctl.d/99-nebula-forward.conf
sysctl -q -p /etc/sysctl.d/99-nebula-forward.conf
tcp_bbr
sed -i 's|^#\?net/ipv4/ip_forward=.*|net/ipv4/ip_forward=1|' /etc/ufw/sysctl.conf
ufw route allow in on "$WGIF" out on "$WAN" comment nebula-wireguard >/dev/null
nat_live_clear /etc/ufw/before.rules
ufw --force enable >/dev/null; ufw reload >/dev/null
if [ -n "$JOIN_URL" ]; then opened="9443 from $CONTROL_IP"; else opened="8444"; fi
[ -n "$WEB" ] || opened="443, 443/udp, $opened"
ok "open: ssh (${SSH_PORTS//$'\n'/, }), 80, $opened, 8445, 8447-8449, 8450/udp${HOP:+ (and $HOP/udp to ${HYPORT:-8450})}, $WGPORT/udp"

step "VPN agent"
# Made again when it no longer runs: a release upgrade replaces the system
# Python and leaves the old one's packages unreachable.
if ! /opt/nebula-vpn-agent/.venv/bin/python -c 'import nebula_agent' 2>/dev/null; then
  rm -rf /opt/nebula-vpn-agent/.venv
  python3 -m venv /opt/nebula-vpn-agent/.venv
fi
# Dependencies only as pinned and hashed in requirements.lock; the agent
# itself is built from the checkout with the build backend from that lock.
{ HTTPS_PROXY=${NEBULA_INSTALL_PROXY:-} /opt/nebula-vpn-agent/.venv/bin/pip install -q --require-hashes ${PAYLOAD:+--no-index --find-links $PAYLOAD/wheels} \
    -r "$REPO/services/vpn-agent/requirements.lock" \
  && /opt/nebula-vpn-agent/.venv/bin/pip install -q --no-deps --no-build-isolation ${PAYLOAD:+--no-index} "$REPO/services/vpn-agent"; } \
  >$WORK/nebula-agent-pip.log 2>&1 || { tail -n 20 $WORK/nebula-agent-pip.log; die "installing the agent failed"; }
FRESH_AGENT_ENV=""
if [ ! -f $ETC/agent.env ]; then
  FRESH_AGENT_ENV=1
  umask 027
  cat > $ETC/agent.env <<EOF
NEBULA_ENV=production
NEBULA_WG_DRIVER=native
NEBULA_WG_INTERFACE=wg0
NEBULA_AGENT_BIND_HOST=$([ -n "$JOIN_URL" ] && echo 0.0.0.0 || echo 172.30.101.1)
NEBULA_AGENT_BIND_PORT=9443
NEBULA_WG_SERVER_PRIVATE_KEY_FILE=$SECRETS/wireguard_server_private_key
NEBULA_AGENT_TLS_CERT_FILE=$SECRETS/agent_tls_cert
NEBULA_AGENT_TLS_KEY_FILE=$SECRETS/agent_tls_key
NEBULA_AGENT_TRUSTED_CLIENT_CA_FILE=$SECRETS/agent_ca
NEBULA_WG_SERVER_ADDRESS=$WG_ADDR
NEBULA_WG_CLIENT_POOL=$WG_POOL
NEBULA_WG_LISTEN_PORT=51820
NEBULA_WG_PUBLIC_ENDPOINT=$PUBLIC_IP:51820
NEBULA_XRAY_ENABLED=true
NEBULA_XRAY_DRIVER=native
NEBULA_XRAY_PUBLIC_HOST=$NEBULA_DOMAIN
NEBULA_XRAY_PUBLIC_PORT=$XPORT
NEBULA_XRAY_HYSTERIA_PORT=${HYPORT:-8450}
NEBULA_XRAY_SNI=$NEBULA_DOMAIN
NEBULA_XRAY_GRPC_ENABLED=true
NEBULA_XRAY_WS_ENABLED=true
NEBULA_XRAY_TCP_ENABLED=true
NEBULA_XRAY_HYSTERIA_ENABLED=true
NEBULA_XRAY_HYSTERIA_OBFS_PASSWORD=$(openssl rand -hex 16)
NEBULA_XRAY_HYSTERIA_HOP_PORTS=$HOP
NEBULA_XRAY_XHTTP_PATH=$XHTTP_PATH
NEBULA_XRAY_WS_PATH=$WS_PATH
NEBULA_XRAY_GRPC_SERVICE_NAME=$GRPC_NAME
NEBULA_XRAY_VMESS_WS_PATH=$VMESS_WS_PATH
NEBULA_XRAY_TLS_CERT_FILE=$CERT/fullchain.pem
NEBULA_XRAY_TLS_KEY_FILE=$CERT/privkey.pem
EOF
  umask 022
fi
# --- Protocols and ports ------------------------------------------------------
# Every setting lives in agent.env, which the agent renders Xray and Hysteria2
# from: editing Xray's config by hand is overwritten at the next change.
agentget() { sed -n "s/^$1=//p" $ETC/agent.env | tail -1; }
# Same value: nothing changes (a rerun must leave agent.env as it is); a new
# one replaces the line in place; a missing one is appended.
agentset() {
  if ! grep -q "^$1=" $ETC/agent.env; then
    printf '%s=%s\n' "$1" "$2" >> $ETC/agent.env
  elif [ "$(agentget "$1")" != "$2" ]; then
    awk -v k="$1" -v v="$2" 'index($0, k "=") == 1 { if (seen++) next; $0 = k "=" v } { print }' \
      $ETC/agent.env > $WORK/agent.env && cat $WORK/agent.env > $ETC/agent.env
  fi
}
# Given on this run: the range the firewall redirect above was written for.
# None is no line at all: the agent refuses an empty range.
if [ -n "${NEBULA_XRAY_HYSTERIA_HOP_PORTS+x}" ]; then
  if [ -n "$HOP" ]; then agentset NEBULA_XRAY_HYSTERIA_HOP_PORTS "$HOP"
  else sed -i '/^NEBULA_XRAY_HYSTERIA_HOP_PORTS=/d' $ETC/agent.env; fi
fi
# The tunnels' DNS goes to this server's resolver; a redirect already set is
# kept. A running Xray only loads the new rule when it restarts (below).
DNS_NEW=""
[ -n "$(agentget NEBULA_XRAY_DNS_REDIRECT)" ] \
  || { agentset NEBULA_XRAY_DNS_REDIRECT 198.18.0.53=127.0.0.1:5354; DNS_NEW=1; }
# Clients come and go through Xray's API and Hysteria2's HTTP auth, without
# restarting either -- a restart drops everyone on the server, at every
# connect and disconnect. The API has no authentication, so it gets a
# loopback address of its own; on a host shared with untrusted local users,
# refuse them 127.25.41.4 (docs/runbooks/deployment.md). A value already set
# is kept.
[ -n "$(agentget NEBULA_XRAY_LIVE_CLIENT_UPDATES)" ] \
  || { agentset NEBULA_XRAY_API_HOST 127.25.41.4; agentset NEBULA_XRAY_LIVE_CLIENT_UPDATES true; }
# Where the DNS tunnel listens (decided above). Its names come from the
# control plane; it forwards only to VLESS Encryption, which it needs.
agentset NEBULA_COTTENDNS_LISTEN "$COTTENDNS_LISTEN"
agentset NEBULA_DNS_ROUTER_LISTEN "$DNS_ROUTER_LISTEN"
# A joined server's WireGuard clients are told its gateway (wireguard_dns);
# a value already set is kept.
[ -z "$JOIN_URL" ] || [ -n "$(agentget NEBULA_WG_CLIENT_DNS)" ] \
  || agentset NEBULA_WG_CLIENT_DNS "${WG_ADDR%/*}"
# Relay (docs/runbooks/relay.md): what /etc/nebula/relay.env says, by the
# same script the panel's relays run through. The agent writes the control
# plane's request where only it and root can; this unit applies it as root,
# after relay-apply.sh checks every value again.
bash "$REPO/infrastructure/relay/relay-apply.sh" "$ETC/relay.env" || die "relay.env could not be applied"
cat > /etc/systemd/system/nebula-relay-apply.service <<UNIT
[Unit]
Description=Apply the relay the control plane asked for
[Service]
Type=oneshot
ExecStart=/bin/bash $REPO/infrastructure/relay/relay-apply.sh /var/lib/nebula/relay/relay.env
UNIT
cat > /etc/systemd/system/nebula-relay-apply.path <<'UNIT'
[Unit]
Description=Watch for the relay the control plane asks for
[Path]
PathChanged=/var/lib/nebula/relay/relay.env
[Install]
WantedBy=multi-user.target
UNIT
install -d -m 750 -o nebula-agent -g nebula-agent /var/lib/nebula/relay
systemctl daemon-reload; systemctl enable --now nebula-relay-apply.path >/dev/null 2>&1
# A joined server follows the releases by itself: once a day it installs the
# newest signed release, if there is one (--update checks the signature and
# never goes backwards). The first server, which holds the database, is
# updated by hand. So is one installed from the offline bundle: --update
# works from a git checkout only, and such a server takes the next bundle.
if [ ! -f $ETC/compose.env ] && ! git -c safe.directory="$REPO" -C "$REPO" rev-parse --git-dir >/dev/null 2>&1; then
  systemctl disable --now nebula-update.timer >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/nebula-update.service /etc/systemd/system/nebula-update.timer
  systemctl daemon-reload
elif [ ! -f $ETC/compose.env ]; then
  cat > /etc/systemd/system/nebula-update.service <<UNIT
[Unit]
Description=Install the newest signed Nebula release
After=network-online.target
[Service]
Type=oneshot
Environment=NEBULA_ASSUME_YES=1
ExecStart=/bin/bash $REPO/install.sh --update
UNIT
  cat > /etc/systemd/system/nebula-update.timer <<'UNIT'
[Unit]
Description=Look for a new Nebula release once a day
[Timer]
OnCalendar=daily
RandomizedDelaySec=3h
Persistent=true
[Install]
WantedBy=timers.target
UNIT
  systemctl daemon-reload; systemctl enable --now nebula-update.timer >/dev/null 2>&1
fi
# name | enable key | port key | default port | proto | profile codes
PROTOCOLS=(
  "gRPC|NEBULA_XRAY_GRPC_ENABLED|NEBULA_XRAY_GRPC_PORT|8447|tcp|vless-grpc-tls"
  "WebSocket|NEBULA_XRAY_WS_ENABLED|NEBULA_XRAY_WS_PORT|8448|tcp|vless-ws-tls"
  "TCP+TLS|NEBULA_XRAY_TCP_ENABLED|NEBULA_XRAY_TCP_PORT|8449|tcp|vless-tcp-tls"
  "Hysteria2|NEBULA_XRAY_HYSTERIA_ENABLED|NEBULA_XRAY_HYSTERIA_PORT|8450|udp|hysteria2"
  "Shadowsocks-2022 (no TLS)|NEBULA_XRAY_SS2022_ENABLED|NEBULA_XRAY_SS2022_PORT|8451|both|shadowsocks-2022"
  "VLESS Encryption (no TLS)|NEBULA_XRAY_VLESSENC_ENABLED|NEBULA_XRAY_VLESSENC_PORT|8453|tcp|vless-enc"
  "VMess raw + WebSocket (no TLS)|NEBULA_XRAY_VMESS_ENABLED|NEBULA_XRAY_VMESS_PORT|8454|tcp|vmess-raw vmess-ws"
  "VLESS REALITY, Vision + XHTTP (no domain needed)|NEBULA_XRAY_REALITY_ENABLED|NEBULA_XRAY_REALITY_PORT|8456|tcp|vless-reality-vision vless-reality-xhttp"
)
ENABLE_CODES=() DISABLE_CODES=() OPEN_PORTS=() CLOSE_PORTS=()
newport="" xhttp="" wgport=""
# The standard set every server offers (docs/runbooks/protocols.md): a new
# install or join turns it on; --configure changes it, by questions or, with
# NEBULA_PROTOCOLS (the names below, space-separated), without any.
STANDARD_PROTOCOLS="grpc ws tcp hysteria ss2022 vlessenc reality"
if [ -n "$FRESH_AGENT_ENV" ] && [ -z "$CONFIGURE" ]; then
  CONFIGURE=1 NEBULA_PROTOCOLS=${NEBULA_PROTOCOLS:-$STANDARD_PROTOCOLS}
fi
# A restore: the protocols the backup has on, on their ports, so the firewall
# opens them again. "none" when it has none (XHTTP and WireGuard only).
if [ -n "$RESTORE_DIR" ] && [ -z "$CONFIGURE" ]; then
  on=""
  for entry in "${PROTOCOLS[@]}"; do
    IFS='|' read -r _ key _ <<<"$entry"
    [ "$(agentget "$key")" = true ] || continue
    short=${key#NEBULA_XRAY_}; short=${short%_ENABLED}; on+=" ${short,,}"
  done
  on=${on# }
  CONFIGURE=1 NEBULA_PROTOCOLS=${on:-none}
fi
if [ -n "$CONFIGURE" ]; then
  [ -n "${NEBULA_PROTOCOLS:-}" ] || [ -t 0 ] \
    || die "--configure asks questions; run it in a terminal, or name the protocols in NEBULA_PROTOCOLS"
  step "Protocols and ports"
  echo "Enter keeps what is set now. XHTTP (through nginx) and WireGuard are always on."
  # With NEBULA_PROTOCOLS: on exactly those, every port and site kept, unless
  # a port is given too (NEBULA_XRAY_GRPC_PORT and the like, as in agent.env;
  # the admin panel gives them all).
  yes_no() {
    local a
    if [ -n "${NEBULA_PROTOCOLS:-}" ]; then [[ " $NEBULA_PROTOCOLS " == *" $3 "* ]]; return; fi
    read -rp "$1 [$2]: " a; a=${a:-$2}; [[ $a =~ ^[Yy] ]]
  }
  ask_port() {
    local a=""; [ -n "${NEBULA_PROTOCOLS:-}" ] || read -rp "  port [$2]: " a; a=${a:-$2}
    [[ $a =~ ^[0-9]+$ ]] && [ "$a" -ge 1 ] && [ "$a" -le 65535 ] || die "'$a' is not a port"
    printf -v "$1" '%s' "$a"
  }
  for entry in "${PROTOCOLS[@]}"; do
    IFS='|' read -r name key portkey default proto codes <<<"$entry"
    was=$(agentget "$key"); was=${was:-false}
    oldport=$(agentget "$portkey"); oldport=${oldport:-$default}
    # VMess and REALITY have a second one, right after the first.
    second=(); case $key in NEBULA_XRAY_VMESS_ENABLED|NEBULA_XRAY_REALITY_ENABLED) second=("$(( oldport + 1 ))/tcp") ;; esac
    short=${key#NEBULA_XRAY_}; short=${short%_ENABLED}; short=${short,,}
    if yes_no "$name" "$([ "$was" = true ] && echo Y || echo n)" "$short"; then
      ask_port newport "${!portkey:-$oldport}"
      agentset "$key" true; agentset "$portkey" "$newport"
      case $key in
        NEBULA_XRAY_SS2022_ENABLED) [ -n "$(agentget NEBULA_XRAY_SS2022_SERVER_KEY)" ] \
          || agentset NEBULA_XRAY_SS2022_SERVER_KEY "$(openssl rand -base64 16)" ;;
        NEBULA_XRAY_VLESSENC_ENABLED) if [ -z "$(agentget NEBULA_XRAY_VLESSENC_DECRYPTION)" ]; then
            pair=$(/usr/local/bin/xray vlessenc 2>/dev/null | grep -oE 'mlkem768x25519plus\.[^" ]+')
            agentset NEBULA_XRAY_VLESSENC_DECRYPTION "$(sed -n 1p <<<"$pair")"
            agentset NEBULA_XRAY_VLESSENC_ENCRYPTION "$(sed -n 2p <<<"$pair")"
          fi ;;
        NEBULA_XRAY_REALITY_ENABLED)
          if [ -z "$(agentget NEBULA_XRAY_REALITY_PRIVATE_KEY)" ]; then
            # `xray x25519` prints the private key, then the public one (named
            # "Public key" or, in newer releases, "Password").
            pair=$(/usr/local/bin/xray x25519 2>/dev/null)
            agentset NEBULA_XRAY_REALITY_PRIVATE_KEY "$(awk -F': *' '/^Private/ {print $NF}' <<<"$pair")"
            agentset NEBULA_XRAY_REALITY_PUBLIC_KEY "$(awk -F': *' '/^(Public|Password)/ {print $NF; exit}' <<<"$pair")"
            agentset NEBULA_XRAY_REALITY_SHORT_ID "$(openssl rand -hex 8)"
          fi
          [ -n "$(agentget NEBULA_XRAY_REALITY_PUBLIC_KEY)" ] || die "xray x25519 gave no key pair"
          # The site whose TLS handshake a probe sees: big, reachable from
          # Iran, TLS 1.3 and HTTP/2. Not www.microsoft.com: Iran drops that
          # name to an address that is not Microsoft's from its datacentres,
          # which breaks it through an Iranian relay; the home
          # line let it through.
          site=${NEBULA_REALITY_SITE:-$(agentget NEBULA_XRAY_REALITY_SERVER_NAME)}; site=${site:-www.speedtest.net}
          a=""; [ -n "${NEBULA_PROTOCOLS:-}" ] || read -rp "  site to borrow [$site]: " a; site=${a:-$site}
          [[ $site =~ ^[A-Za-z0-9.-]+$ ]] || die "'$site' is not a host name"
          agentset NEBULA_XRAY_REALITY_SERVER_NAME "$site"
          agentset NEBULA_XRAY_REALITY_DEST "$site:443" ;;
      esac
      [ "$was" = true ] && [ "$oldport" != "$newport" ] && CLOSE_PORTS+=("$oldport/$proto" "${second[@]}")
      OPEN_PORTS+=("$newport/$proto")
      [ "$key" = NEBULA_XRAY_VMESS_ENABLED ] && OPEN_PORTS+=("$(( newport + 1 ))/tcp") \
        && agentset NEBULA_XRAY_VMESS_WS_PORT "$(( newport + 1 ))"
      [ "$key" = NEBULA_XRAY_REALITY_ENABLED ] && OPEN_PORTS+=("$(( newport + 1 ))/tcp") \
        && agentset NEBULA_XRAY_REALITY_XHTTP_PORT "$(( newport + 1 ))"
      if [ "$was" != true ]; then read -ra list <<<"$codes"; ENABLE_CODES+=("${list[@]}"); fi
    else
      agentset "$key" false
      if [ "$was" = true ]; then CLOSE_PORTS+=("$oldport/$proto" "${second[@]}"); read -ra list <<<"$codes"; DISABLE_CODES+=("${list[@]}"); fi
    fi
  done
  oldxhttp=$(agentget NEBULA_XRAY_PUBLIC_PORT); oldxhttp=${oldxhttp:-8445}
  echo "XHTTP"; ask_port xhttp "${NEBULA_XRAY_PUBLIC_PORT:-$oldxhttp}"
  if [ "$xhttp" != "$oldxhttp" ]; then
    agentset NEBULA_XRAY_PUBLIC_PORT "$xhttp"
    also_listen "$xhttp" /etc/nginx/conf.d/xray-8445.conf
    # 443 also carries the panel and API, 8445 the CDN route: both stay open.
    [[ $oldxhttp =~ ^(443|8445)$ ]] || {
      sed -i "/listen \(\[::\]:\)\?$oldxhttp ssl/d" /etc/nginx/conf.d/xray-8445.conf; CLOSE_PORTS+=("$oldxhttp/tcp"); }
    OPEN_PORTS+=("$xhttp/tcp")
  fi
  oldwg=$(agentget NEBULA_WG_LISTEN_PORT); oldwg=${oldwg:-51820}
  echo "WireGuard"; ask_port wgport "${NEBULA_WG_LISTEN_PORT:-$oldwg}"
  if [ "$wgport" != "$oldwg" ]; then
    agentset NEBULA_WG_LISTEN_PORT "$wgport"
    sed -i "s/^ListenPort = .*/ListenPort = $wgport/" "/etc/wireguard/$WGIF.conf"
    systemctl restart "wg-quick@$WGIF"
    CLOSE_PORTS+=("$oldwg/udp"); OPEN_PORTS+=("$wgport/udp")
  fi
fi

# A restore onto a new server, or a changed address: WireGuard clients dial this.
WG_PORT=$(agentget NEBULA_WG_LISTEN_PORT); WG_PORT=${WG_PORT:-51820}
sed -i "s#^NEBULA_WG_PUBLIC_ENDPOINT=.*#NEBULA_WG_PUBLIC_ENDPOINT=$PUBLIC_IP:$WG_PORT#" $ETC/agent.env
chown root:nebula-agent $ETC/agent.env; chmod 0640 $ETC/agent.env
# Older versions logged addresses. An engine that runs keeps its log level until
# it is restarted, so note it before the files are replaced.
LOGS_OLD=""
grep -qs 'HYSTERIA_LOG_LEVEL=info' /etc/systemd/system/nebula-hysteria.service && LOGS_OLD=1
cp "$REPO/services/vpn-agent/deploy/nebula-vpn-agent.service" "$REPO"/infrastructure/systemd/nebula-{xray,hysteria}.service \
  "$REPO/infrastructure/systemd/nebula-alert@.service" /etc/systemd/system/
for unit in nebula-configure.service nebula-configure.path; do
  sed "s#/opt/nebula#$REPO#g" "$REPO/infrastructure/systemd/$unit" > /etc/systemd/system/$unit
done
systemctl daemon-reload
systemctl enable --now nebula-configure.path >/dev/null 2>&1
if [ ! -f $SECRETS/agent_tls_key ]; then
  if [ -n "$JOIN_URL" ]; then
    [ -n "$JOIN_TOKEN" ] || die "this server is not enrolled yet; run it with --join <API address> --token <token>"
    token=$JOIN_TOKEN control_plane=$JOIN_URL agent_host=$PUBLIC_IP
  else
    token=$(api create-enrollment-token --label "${NEBULA_DOMAIN%%.*}" | grep -oE 'v1\.[A-Za-z0-9._-]+')
    control_plane="https://$APIHOST:8444" agent_host=172.30.101.1
  fi
  # The flag the apps show: NEBULA_COUNTRY, else the country Cloudflare
  # places this server's address in (asked directly, not through an install
  # proxy). Nothing found leaves it to the panel.
  country=${NEBULA_COUNTRY:-$(curl -fsS --noproxy '*' --max-time 5 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null \
    | sed -n 's/^loc=\([A-Z][A-Z]\)$/\1/p' | grep -vx XX || true)}
  enrolled=$( set -a; . $ETC/agent.env; set +a
    printf '%s' "$token" | /opt/nebula-vpn-agent/.venv/bin/nebula-agent-enroll \
      --control-plane "$control_plane" --public-host "$NEBULA_DOMAIN" --agent-host "$agent_host" \
      ${country:+--country "$country"} ) \
    || die "enrolling this server failed: the token may be used or expired (make a new one with Add server)"
  # Its code on the control plane, for the commands --configure prints.
  remember NEBULA_SERVER_CODE "$(sed -n 's/^enrolled as //p' <<<"$enrolled")"
  JUST_ENROLLED=1
  chmod 0644 $SECRETS/agent_ca $SECRETS/agent_tls_cert
fi
for p in "${CLOSE_PORTS[@]}"; do
  for one in $( [ "${p#*/}" = both ] && echo "${p%/*}/tcp ${p%/*}/udp" || echo "$p" ); do
    ufw delete allow "$one" >/dev/null 2>&1 || true
  done
done
for p in "${OPEN_PORTS[@]}"; do
  for one in $( [ "${p#*/}" = both ] && echo "${p%/*}/tcp ${p%/*}/udp" || echo "$p" ); do
    ufw allow "$one" comment nebula >/dev/null
  done
done
[ -n "$CONFIGURE" ] && { nginx -t >/dev/null 2>&1 && systemctl reload-or-restart nginx; nat_live_clear /etc/ufw/before.rules; ufw reload >/dev/null; }
systemctl enable nebula-vpn-agent >/dev/null 2>&1; systemctl restart nebula-vpn-agent
for _ in $(seq 1 30); do [ -f /etc/nebula/xray/config.json ] && break; sleep 1; done
systemctl enable --now nebula-xray nebula-hysteria >/dev/null 2>&1
# ponytail: a fixed pause for the agent to render the new DNS rule; a slower
# agent leaves the old one until Xray's next restart.
[ -z "$DNS_NEW$LOGS_OLD" ] || { sleep 5; systemctl restart nebula-xray; }
if [ -n "$LOGS_OLD" ]; then
  systemctl restart nebula-hysteria
  warn "earlier versions wrote people's addresses to this server's logs; new lines no longer do. To delete the old ones (this clears the WHOLE system log and nginx's):
       journalctl --rotate && journalctl --vacuum-time=1s
       rm -f /var/log/syslog.* /var/log/nginx/{access,error}.log.*
       truncate -c -s 0 /var/log/syslog /var/log/nginx/{access,error}.log"
fi
# Restarted by systemd again and again, a broken agent looks started.
for i in $(seq 1 30); do
  [ -z "$(ss -Hltn "sport = :9443")" ] || break
  [ "$i" -lt 30 ] || die "the VPN agent does not start: journalctl -u nebula-vpn-agent"
  sleep 1
done
ok "agent running; server enrolled${JOIN_URL:+ with $JOIN_URL}"

if [ -z "$JOIN_URL" ]; then
step "Protocols"
server=$(compose exec -T postgres sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc "select code from vpn_servers order by created_at limit 1"' | tr -d '\r')
# gRPC, WebSocket, TCP and Hysteria2 (the first four) only while they are on
# here: a rerun must not offer apps what --configure or the panel turned off.
offered=(wireguard-native wireguard-native-adblock vless-xhttp-tls vless-xhttp-tls-adblock)
for entry in "${PROTOCOLS[@]:0:4}"; do
  IFS='|' read -r _ key _ _ _ code <<<"$entry"
  [ "$(agentget "$key")" != true ] || offered+=("$code" "$code-adblock")
done
# One batch: every start of the command takes seconds.
{
  printf 'seed-%s\n' wireguard-protocol wireguard-adblock-profile vless-xhttp-protocol vless-xhttp-adblock-protocol \
    vless-grpc-protocol vless-grpc-adblock-protocol vless-ws-protocol vless-ws-adblock-protocol \
    vless-tcp-protocol vless-tcp-adblock-protocol hysteria2-protocol hysteria2-adblock-protocol
  printf "enable-server-capability --server-code $server --protocol-profile-code %s\n" "${offered[@]}"
} | api batch >/dev/null
ok "${#offered[@]} protocol profiles on server $server"
fi
if [ -n "$CONFIGURE" ] && [ -z "$JOIN_URL" ]; then
  server=$(compose exec -T postgres sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc "select code from vpn_servers where agent_host = '"'"'172.30.101.1'"'"' limit 1"' | tr -d '\r')
  {
    if grep -q shadowsocks <<<"${ENABLE_CODES[*]}"; then echo seed-ss2022-protocol; fi
    if grep -qE 'vless-enc|vmess|reality' <<<"${ENABLE_CODES[*]}"; then echo seed-direct-protocols; fi
    # "-": not every protocol has an ad-blocking twin.
    for code in "${ENABLE_CODES[@]}"; do
      echo "enable-server-capability --server-code $server --protocol-profile-code $code"
      echo "-enable-server-capability --server-code $server --protocol-profile-code $code-adblock"
    done
    for code in "${DISABLE_CODES[@]}"; do
      echo "disable-server-capability --server-code $server --protocol-profile-code $code"
      echo "-disable-server-capability --server-code $server --protocol-profile-code $code-adblock"
    done
  } | api batch >/dev/null
  ok "the main server offers what $server serves"
elif [ -n "$CONFIGURE" ]; then
  # The control plane reads what this server serves at its next usage poll
  # and offers what is new; one turned off here, turn off in the panel too.
  [ ${#ENABLE_CODES[@]} -eq 0 ] || ok "the main server offers the new protocols within a minute"
  if [ ${#DISABLE_CODES[@]} -gt 0 ]; then
    warn "on the main server (in its API container), turn the removed protocols off:"
    for code in "${DISABLE_CODES[@]}"; do echo "    nebula-api disable-server-capability --server-code ${NEBULA_SERVER_CODE:-<this server>} --protocol-profile-code $code"; done
  fi
fi
# A run from the admin panel (infrastructure/configure/apply-request.py): the
# profiles turned on and off, so the control plane offers exactly those.
if [ -n "$CONFIGURE" ] && [ -n "${NEBULA_CODES_FILE:-}" ]; then
  printf 'enable %s\ndisable %s\n' "${ENABLE_CODES[*]}" "${DISABLE_CODES[*]}" > "$NEBULA_CODES_FILE"
fi

# DNS tunnel names given here go to the control plane, which keeps them (the
# panel shows and changes them from then on) and tells this server's agent.
# A tunnel set up before that keeps its key, so apps that hold it keep working.
if [ -n "$COTTENDNS_DOMAIN" ]; then
  if [ -z "$JOIN_URL" ]; then
    keep=(); [ -s $SECRETS/cottendns_key ] && keep=(--key-file /dev/stdin)
    if api set-dns-tunnel --server-code "$server" --domains "$COTTENDNS_DOMAIN" "${keep[@]}" \
        < "$( [ ${#keep[@]} -gt 0 ] && echo $SECRETS/cottendns_key || echo /dev/null )"; then
      sed -i '/^NEBULA_COTTENDNS_DOMAINS=/d' "$STATE" $ETC/agent.env
      rm -f $SECRETS/cottendns_key
    else
      warn "the DNS tunnel was not saved. Set it in the admin panel: Servers, DNS tunnel"
    fi
  else
    warn "set this server's DNS tunnel ($COTTENDNS_DOMAIN) in the admin panel: Servers, DNS tunnel"
  fi
elif [ -z "$JOIN_URL" ] && ! grep -q '^NEBULA_DNS_TUNNEL_GIVEN=' "$STATE" 2>/dev/null; then
  # The first server's own tunnel, as every joining server gets one; once
  # only, so a tunnel removed in the panel stays removed on later runs.
  if api set-dns-tunnel --server-code "$server" --default; then
    remember NEBULA_DNS_TUNNEL_GIVEN 1
    api dns-records --apply >/dev/null 2>&1 || true
  fi
fi
# A new server gets a DNS tunnel (unless the deployment says otherwise),
# which answers only on port 53 of this server's address.
[ -z "${JUST_ENROLLED:-}" ] || [ -n "$DNS_TUNNEL_PORT" ]   || warn "port 53 on this server's address is in use, so its DNS tunnel cannot answer: free it, or remove the tunnel in the admin panel (Servers, DNS tunnel)"

step "Checking what clients will see"
# Right after the restarts above, a connection to this host's own address can
# go unanswered for a few seconds (every endpoint answers a minute later), so
# only a failure that lasts is reported.
for attempt in 1 2 3; do
  if report=$( set -a; . $ETC/agent.env; set +a; /opt/nebula-vpn-agent/.venv/bin/nebula-agent-check 2>&1 ); then break; fi
  [ $attempt = 3 ] || sleep 15
done
grep -E '^\[' <<<"$report" || true
grep -q '^\[FAIL' <<<"$report" && warn "an endpoint did not answer; check the firewall and nginx, then rerun"

if [ -n "$JOIN_URL" ]; then
  # Its own security check: findings are saved for the control plane, which
  # mails them; the first server's health check covers it there.
  cp "$REPO"/infrastructure/systemd/nebula-security-check.{service,timer} /etc/systemd/system/
  systemctl daemon-reload; systemctl enable --now nebula-security-check.timer >/dev/null 2>&1
  cat <<EOF

${green}${bold}This server has joined.${reset}

  It appears in the admin panel under Server health. Assign it to users
  there; its protocols were enabled when it enrolled.
  To update later:  sudo ./install.sh --update

EOF
  exit 0
fi

# --- Upkeep --------------------------------------------------------------------
# Every 15 minutes each server's WireGuard peers and Xray clients are matched
# to the database (a revoked device loses access, a rebuilt server gets its
# clients back) and usage is collected; once a week old history is pruned.

step "Upkeep"
for unit in nebula-reconcile.service nebula-reconcile.timer nebula-prune.service nebula-prune.timer; do
  sed "s#/opt/nebula#$REPO#g" "$REPO/infrastructure/systemd/$unit" > /etc/systemd/system/$unit
done
systemctl daemon-reload; systemctl enable --now nebula-reconcile.timer nebula-prune.timer >/dev/null 2>&1
systemctl start nebula-reconcile.service || warn "the first sweep failed: journalctl -u nebula-reconcile.service"
ok "reconciled every 15 minutes, pruned weekly"

# --- Backups -------------------------------------------------------------------

step "Backups"
NEW_BACKUP_KEY=""
if ! grep -qs '^NEBULA_BACKUP_AGE_RECIPIENT=' $ETC/backup.env; then
  if [ -f $ETC/backup-key.txt ]; then
    NEW_BACKUP_KEY=$ETC/backup-key.txt
  else
    # A new path: age-keygen will not write into an existing file.
    NEW_BACKUP_KEY=$(mktemp -d)/backup-key.txt
    (umask 077; age-keygen -o "$NEW_BACKUP_KEY" 2>/dev/null)
  fi
  printf 'NEBULA_BACKUP_AGE_RECIPIENT=%s\n' "$(age-keygen -y "$NEW_BACKUP_KEY")" >> $ETC/backup.env
  chmod 0640 $ETC/backup.env
fi
backupset() { sed -i "/^$1=/d" $ETC/backup.env; printf '%s=%s\n' "$1" "$2" >> $ETC/backup.env; }
# The uploader, even with backups kept here: a bucket can be chosen later in
# the admin panel (Settings > Backups), which overrides what is set below.
aws --version >/dev/null 2>&1 || apt-get -qq install -y awscli >/dev/null 2>&1 || {
  rm -rf /opt/nebula-awscli; python3 -m venv /opt/nebula-awscli && /opt/nebula-awscli/bin/pip install -q awscli \
    && ln -sf /opt/nebula-awscli/bin/aws /usr/local/bin/aws; } || warn "could not install the AWS CLI; off-site uploads will fail until it is"
if [ "${NEBULA_BACKUP_OFFSITE:-local}" = b2 ]; then
  backupset NEBULA_BACKUP_B2_BUCKET "$NEBULA_BACKUP_B2_BUCKET"
  backupset NEBULA_BACKUP_B2_ENDPOINT "$NEBULA_BACKUP_B2_ENDPOINT"
  backupset NEBULA_BACKUP_B2_KEY_ID_FILE $SECRETS/b2_key_id
  backupset NEBULA_BACKUP_B2_APPLICATION_KEY_FILE $SECRETS/b2_application_key
fi
for unit in nebula-backup.service nebula-backup.timer; do
  sed "s#/opt/nebula#$REPO#g" "$REPO/infrastructure/systemd/$unit" > /etc/systemd/system/$unit
done
systemctl daemon-reload; systemctl enable --now nebula-backup.timer >/dev/null 2>&1
systemctl start nebula-backup.service || warn "the first backup failed: journalctl -u nebula-backup.service"
latest=$(ls -t /var/backups/nebula/nebula-backup-*.tar.gz.age 2>/dev/null | head -1 || true)
ok "daily, encrypted, kept 14 days in /var/backups/nebula${latest:+ (latest: $(basename "$latest"))}"

# --- Alerts --------------------------------------------------------------------
# Every 20 minutes this server checks itself and, through the control plane,
# every joined server (docs/runbooks/monitoring.md); a problem is mailed the
# way account mail goes. NEBULA_ALERT_EMAIL: where to (the admin by default),
# or "off". Both this and the traffic limit can be changed later in the admin
# panel (Settings > Alerts), which then takes precedence.

step "Alerts"
NEBULA_ALERT_EMAIL=${NEBULA_ALERT_EMAIL:-$NEBULA_ADMIN_EMAIL}
[ "$NEBULA_ALERT_EMAIL" = off ] || [[ $NEBULA_ALERT_EMAIL == *@*.* ]] \
  || die "NEBULA_ALERT_EMAIL '$NEBULA_ALERT_EMAIL' is not an email address (or off)"
remember NEBULA_ALERT_EMAIL "$NEBULA_ALERT_EMAIL"
# Traffic nobody accounts for is how strangers using a server show up: the
# health check alerts above this many GB a day in and out (0 turns it off).
NEBULA_ALERT_TRAFFIC_GB_PER_DAY="${NEBULA_ALERT_TRAFFIC_GB_PER_DAY:-300}"
[[ "$NEBULA_ALERT_TRAFFIC_GB_PER_DAY" =~ ^[0-9]+$ ]] || die "NEBULA_ALERT_TRAFFIC_GB_PER_DAY must be a number of GB (0 is off)"
remember NEBULA_ALERT_TRAFFIC_GB_PER_DAY "$NEBULA_ALERT_TRAFFIC_GB_PER_DAY"
agentset NEBULA_ALERT_TRAFFIC_GB_PER_DAY "$NEBULA_ALERT_TRAFFIC_GB_PER_DAY"
# Passwords kept on purpose are not mailed about every day.
agentset NEBULA_ALERT_SSH_PASSWORDS "$([ "${NEBULA_SSH_KEY_ONLY:-}" = no ] && echo false || echo true)"
# Only lines that no longer apply go: a rerun leaves agent.env as it is.
agentdel() { for key; do sed -i "/^$key=/d" $ETC/agent.env; done; }
SMTP_KEYS=(NEBULA_ALERT_SMTP_HOST NEBULA_ALERT_SMTP_PORT NEBULA_ALERT_SMTP_USERNAME NEBULA_ALERT_SMTP_PASSWORD_FILE)
if [ "$NEBULA_ALERT_EMAIL" = off ] || [ "$NEBULA_EMAIL_MODE" = skip ]; then
  agentdel NEBULA_ALERT_RECIPIENT NEBULA_ALERT_SENDER NEBULA_ALERT_API_KEY_FILE "${SMTP_KEYS[@]}"
  alerts="checked, but not mailed ($([ "$NEBULA_EMAIL_MODE" = skip ] && echo "email is off" || echo "NEBULA_ALERT_EMAIL=off"))"
else
  agentset NEBULA_ALERT_RECIPIENT "$NEBULA_ALERT_EMAIL"
  agentset NEBULA_ALERT_SENDER "$NEBULA_EMAIL_FROM"
  agentset NEBULA_ALERT_HOSTNAME "${NEBULA_DOMAIN%%.*}"
  if [ "$NEBULA_EMAIL_MODE" = smtp ]; then
    agentset NEBULA_ALERT_SMTP_HOST "$NEBULA_SMTP_HOST"
    agentset NEBULA_ALERT_SMTP_PORT "$NEBULA_SMTP_PORT"
    agentset NEBULA_ALERT_SMTP_USERNAME "$NEBULA_SMTP_USERNAME"
    agentset NEBULA_ALERT_SMTP_PASSWORD_FILE $SECRETS/smtp_password
    agentdel NEBULA_ALERT_API_KEY_FILE
  else
    agentset NEBULA_ALERT_API_KEY_FILE $SECRETS/resend_api_key
    agentdel "${SMTP_KEYS[@]}"
  fi
  alerts="mailed to $NEBULA_ALERT_EMAIL"
fi
cp "$REPO"/infrastructure/systemd/nebula-healthcheck.{service,timer} /etc/systemd/system/
systemctl daemon-reload; systemctl enable --now nebula-healthcheck.timer >/dev/null 2>&1
ok "this server and the joined ones checked every 20 minutes; problems $alerts"

# --- The administrator --------------------------------------------------------

step "Administrator account"
if [ "$(compose exec -T postgres sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc "select count(*) > 0 from admin_users"' | tr -d '\r')" = t ]; then
  ok "an administrator already exists"
elif [ -t 0 ]; then
  echo "Choose the password for $NEBULA_ADMIN_EMAIL (at least 12 characters):"
  for _ in 1 2 3; do compose exec api nebula-api seed-admin --email "$NEBULA_ADMIN_EMAIL" && break; done
else
  warn "no terminal. Create the administrator with:"
  echo "  docker compose -p $PROJECT --env-file $ETC/compose.env -f $COMPOSE_FILE exec api nebula-api seed-admin --email $NEBULA_ADMIN_EMAIL"
fi

# --- Email check ----------------------------------------------------------------
# A wrong key, sender or password shows here, not at the first sign-up.

if [ "$NEBULA_EMAIL_MODE" != skip ] && [ -t 0 ]; then
  step "Email check"
  read -rp "Send a test email to $NEBULA_ADMIN_EMAIL now? [Y/n]: " send_test
  if [[ ${send_test:-Y} =~ ^[Yy] ]]; then
    if compose exec -T worker python -m nebula_worker.send_test "$NEBULA_ADMIN_EMAIL"; then
      ok "sent; check the inbox (and spam) of $NEBULA_ADMIN_EMAIL"
    else
      warn "not sent. Fix it in the admin panel (Settings > Email), or rerun sudo ./install.sh and answer y to 'Change it?' under Email delivery"
    fi
  fi
fi

# Such a server holds no keys, so nobody can connect to it: after a restore
# everything above said ok about one.
idle=$(compose exec -T postgres sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc "select code from vpn_servers where state = '"'disabled'"' order by code"' 2>/dev/null | tr -d '\r' | paste -sd ' ' || true)
[ -z "$idle" ] || warn "out of service, so nobody can connect there: $idle. Change it in the admin panel (Servers)."

cat <<EOF

${green}${bold}Nebula is installed.${reset}

  Admin panel   https://$PANEL$WEB   (sign in as $NEBULA_ADMIN_EMAIL)
  App server    https://$APIHOST$WEB  (the app's "Connect to your server" screen;
                the panel also shows it as a pairing link and QR code)

EOF
[ "$NEBULA_EMAIL_MODE" = skip ] && echo "  Email is not set up yet; people cannot get activation links. Rerun ./install.sh to add it."
echo "  To update later:  sudo ./install.sh --update"
echo "  To rebuild after losing this server:  sudo ./install.sh --restore <backup file>"

LEFT_KEY=${NEW_BACKUP_KEY:-}
[ -z "$LEFT_KEY" ] && [ -f $ETC/backup-key.txt ] && [ -t 0 ] && LEFT_KEY=$ETC/backup-key.txt
[ -n "$LEFT_KEY" ] && hand_over_key "$LEFT_KEY"
rm -rf "$WORK"
