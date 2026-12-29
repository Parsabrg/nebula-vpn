import 'dart:async';
import 'dart:io';

import '../diagnostics/debug_log.dart';
import '../tunnel/kill_switch_block.dart';
import '../tunnel/tunnel_traffic.dart';
import 'linux_tunnel_config.dart';

/// The root helper for the Linux tunnel, run through pkexec -- the
/// desktop's own password prompt -- as the Windows supervisor is run through
/// UAC.
///
/// Arguments: engine, config, state directory, owner pid, owner start time,
/// comma-separated DNS servers, and 1 for the kill switch (see the script). The engine is the bundled xray's or
/// hysteria's path, or `wireguard` for the kernel's WireGuard set up with
/// `wg`. Every argument is
/// checked before anything runs as root: the engine must be this app's
/// xray, the config and state must belong to the person who asked, the DNS
/// servers and WireGuard addresses must be addresses. The engine itself runs
/// as that person, allowed only to manage the network.
///
/// It brings up the `nebula` interface, routes everything without the
/// tunnel's mark into it (xray and Hysteria2: everything, IPv4 and IPv6,
/// Hysteria2's server kept out by a rule as it cannot mark its socket;
/// WireGuard: its AllowedIPs, with IPv6 blocked when they carry none, so
/// nothing leaves by v6 around it), and points the system's DNS at the tunnel. Then it waits,
/// and ends the session -- undoing all of it -- when the app asks (a `stop`
/// file), when the engine or interface goes, or when the app itself is gone.
/// Files it leaves for the app, in [linuxSessionOutputs] (root's, not the
/// person's): xray.pid (the engine, or the helper itself for WireGuard),
/// routes-ready, handshake (WireGuard's latest, as Unix seconds),
/// startup.error, runtime.error, restarting, swapped-N, stopped.
///
/// An engine that dies is started again here, with the config it ran: the
/// app would have to ask for the password. The app shows it by the file
/// `restarting`, and forbids it with one named `no-restart`.
///
/// A changed routing setting swaps the engine alone (see
/// [swapLinuxVpnEngine]): the kill switch, the DNS guard and the routing
/// rules stay, and nothing asks for the password again.
///
/// The .deb installs it root-owned as [linuxInstalledHelper] with a polkit
/// action of its own, so the prompt names Nebula VPN; that copy runs only
/// the engines installed beside it. Elsewhere (a portable folder) the app
/// writes it to its temp folder and runs it through /bin/bash, trusting that
/// folder as much as the person's account does.
///
const String linuxInstalledHelper = '/usr/lib/nebula-vpn/nebula-vpn-helper';

/// Where the root helper leaves its files for the session in [state]: a
/// folder only root can change, so a link planted in the person's own
/// folder can never redirect a write made as root.
String linuxSessionOutputs(String state) =>
    '/run/nebula-vpn-out/${state.split('/').last}';

/// The engine the installed helper insists on.
const String linuxInstalledEngine =
    '/opt/nebula-vpn/data/flutter_assets/assets/linux_runtime/xray';

/// The helper's engine argument for WireGuard.
const String linuxWireGuardEngine = 'wireguard';

const String linuxVpnSupervisorScript = r'''#!/bin/bash
set -u
ENGINE="$1"; CONFIG="$2"; STATE="$3"; OWNER="$4"; OWNER_START="$5"; DNS="$6"; KILL="${7:-0}"
# IPv4 addresses that leave around the tunnel: the DNS tunnel's resolvers,
# reached by its engine, which runs as the person and cannot mark.
BYPASS="${8:-}"
# IPv4 addresses the kill switch lets out besides the server's: the DNS
# tunnel's resolvers. Its engine runs as the person and cannot mark either.
ALLOW="${9:-}"
# A second xray config, for the engine that carries WARP's client out. On its
# own, so swapping the first leaves WARP connected.
BRIDGE="${10:-}"
DEV=nebula
MARK=51888
TABLE=51888
child=""
created=""
routed=""
server_ip=""
run_config=""
wg_config=""
dns_mode=""
guarded=""
blocking=""
bridge_child=""
bridge_config=""
swapping=""
held=""

fail() {
  # Mid-session the kill switch has to hold, as for any tunnel that dies.
  [ -n "$swapping" ] && tunnel_lost "$1"
  printf '%s' "$1" > "$OUT/startup.error"; exit 1
}

# --- checks, before anything runs as root -------------------------------
[ -d "$STATE" ] && [ ! -L "$STATE" ] || exit 1
owner_uid="${PKEXEC_UID:-}"
[ -n "$owner_uid" ] && [ "$(stat -c %u "$STATE")" = "$owner_uid" ] || exit 1
# What root writes goes to a folder only root can change, never the
# person's own: there a link planted under a known name would have root
# overwrite whatever it points at. The app reads it from here; the one
# thing it writes, the stop request, root only checks for.
session="$(basename "$STATE")"
[[ "$session" =~ ^[A-Za-z0-9._-]{1,80}$ ]] || exit 1
OUT_ROOT=/run/nebula-vpn-out
[ -L "$OUT_ROOT" ] && exit 1
install -d -m 755 -o root -g root "$OUT_ROOT" || exit 1
find "$OUT_ROOT" -mindepth 1 -maxdepth 1 -mmin +1440 -exec rm -rf {} + 2>/dev/null
OUT="$OUT_ROOT/$session"
rm -rf "$OUT"
install -d -m 755 -o root -g root "$OUT" || exit 1
[[ "$OWNER" =~ ^[0-9]+$ ]] && [[ "$OWNER_START" =~ ^[0-9]+$ ]] || exit 1
[ -f "$CONFIG" ] && [ ! -L "$CONFIG" ] || fail "Linux could not find the VPN configuration."
[ "$(dirname "$CONFIG")" = "$STATE" ] || fail "Linux refused an unexpected VPN configuration."
if [ -n "$BRIDGE" ]; then
  [ -f "$BRIDGE" ] && [ ! -L "$BRIDGE" ] && [ "$(dirname "$BRIDGE")" = "$STATE" ] || fail "Linux refused an unexpected VPN configuration."
fi
[ "$KILL" = 0 ] || [ "$KILL" = 1 ] || exit 1
if [ "$KILL" = 1 ] && ! command -v nft > /dev/null 2>&1; then
  fail "Linux needs nftables for the kill switch. Install nftables, or turn the kill switch off."
fi
are_addresses() {
  for d in ${1//,/ }; do [[ "$d" =~ ^[0-9a-fA-F:.]+$ ]] || return 1; done
}
are_addresses "$DNS" || fail "Linux refused a DNS server that is not an address."
# An IPv4 address or range, or an IPv6 address.
is_address() {
  [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$ || "$1" =~ ^[0-9a-fA-F:.]*:[0-9a-fA-F:.]*$ ]]
}
bypass_count=0
for b in ${BYPASS//,/ }; do
  is_address "$b" || fail "Linux refused a resolver that is not an address."
  bypass_count=$((bypass_count + 1))
done
[ "$bypass_count" -le 64 ] || fail "Linux refused too many resolvers."
allow_count=0
for a in ${ALLOW//,/ }; do
  is_address "$a" || fail "Linux refused a resolver that is not an address."
  allow_count=$((allow_count + 1))
done
[ "$allow_count" -le 64 ] || fail "Linux refused too many resolvers."
engine_name="$(basename "$ENGINE")"
if [ "$ENGINE" = wireguard ]; then
  command -v wg > /dev/null 2>&1 || fail "Linux needs WireGuard tools for this protocol. Install the wireguard-tools package."
else
  case "$engine_name" in xray|hysteria) ;; *) fail "Linux refused an unexpected VPN engine." ;; esac
  [ -x "$ENGINE" ] || fail "Linux could not find the VPN engine."
  command -v setpriv > /dev/null 2>&1 || fail "Linux needs setpriv to start the VPN engine. Install util-linux."
  if [ "$0" = /usr/lib/nebula-vpn/nebula-vpn-helper ] && [ "$ENGINE" != "/opt/nebula-vpn/data/flutter_assets/assets/linux_runtime/$engine_name" ]; then
    fail "Linux refused an unexpected VPN engine."
  fi
fi

owner_alive() {
  # Field 22 is the start time: a pid reused by another process differs. One
  # that has ended may stay listed, as a zombie (field 3).
  [ "$(awk '$3 !~ /[ZX]/ {print $22}' "/proc/$OWNER/stat" 2>/dev/null)" = "$OWNER_START" ]
}

# A block nobody is left to lift goes when the person signs out: systemd
# removes this folder then. Without one, only the app or a restart ends it.
seat="/run/user/$owner_uid"
[ -d "$seat" ] || seat=/
signed_in() { [ -d "$seat" ]; }
# Removing the package takes the block away.
block_there() { nft list table inet nebula_hold > /dev/null 2>&1; }

# Whether an earlier session's helper still holds its block (hold_block).
someone_holds() {
  local file pid start
  for file in "$OUT_ROOT"/*/held; do
    [ -e "$file" ] && [ ! -e "${file%/held}/stopped" ] || continue
    read -r pid start < "$file"
    [ "$(awk '{print $22}' "/proc/$pid/stat" 2>/dev/null)" = "$start" ] && return 0
  done
  return 1
}

# Hysteria's TUN adds an IPv6 rule for its own interface, to a table of its
# own, even with no routes asked of it, and leaves it behind (measured).
# Only this tunnel's interface has this name.
drop_interface_rules() {
  for v in -4 -6; do
    ip "$v" rule show 2>/dev/null \
      | sed -n "s/^\([0-9]*\):.* oif $DEV .*lookup \([0-9][0-9]*\).*/\1 \2/p" \
      | while read -r prio table; do
          ip "$v" rule del priority "$prio" oif "$DEV" 2>/dev/null
          [ "$table" -gt 255 ] && ip "$v" route flush table "$table" 2>/dev/null
        done
  done
}

# Adds or deletes the rule that keeps an address outside the tunnel.
around() {
  local family=-4
  [[ "$2" == *:* ]] && family=-6
  ip "$family" rule "$1" to "$2" lookup main priority 8999
}

# While the tunnel's resolv.conf is in place the computer's own waits beside
# it, on disk: after a power cut the next session still puts it back. The
# first line tells the two apart, as both can name the same resolver.
CONF=/etc/resolv.conf
KEPT=/etc/resolv.conf.before-nebula-vpn
CONF_MARK='# Nebula VPN, until it disconnects.'
is_our_conf() {
  [ ! -L "$CONF" ] && [ "$(head -n 1 "$CONF" 2>/dev/null)" = "$CONF_MARK" ]
}
# One written by something else since stays: it is newer than the one kept.
give_back_resolv_conf() {
  if is_our_conf; then
    if [ -L "$KEPT" ]; then
      mv -fT "$KEPT" "$CONF"
    elif [ -e "$KEPT" ]; then
      # Into the file that is there: one mounted from outside, as in a
      # container, cannot be replaced.
      cat "$KEPT" > "$CONF"
    else
      rm -f "$CONF"
    fi
  fi
  rm -f "$KEPT"
}

# Everything of the session but its block. Once: what a hold has undone may
# since be another session's.
undo_tunnel() {
  if [ -n "$child" ]; then
    kill "$child" 2>/dev/null
    wait "$child" 2>/dev/null
  fi
  [ -n "$bridge_child" ] && kill "$bridge_child" 2>/dev/null
  if [ -n "$routed" ]; then
    [ -n "$server_ip" ] && around del "$server_ip" 2>/dev/null
    for b in ${BYPASS//,/ }; do around del "$b" 2>/dev/null; done
    for v in -4 -6; do
      ip "$v" rule del priority 9000 2>/dev/null
      ip "$v" rule del priority 9001 2>/dev/null
      ip "$v" route flush table "$TABLE" 2>/dev/null
    done
  fi
  [ -n "$created" ] && ip link del "$DEV" 2>/dev/null
  [ -n "$child" ] && drop_interface_rules
  [ "$dns_mode" = resolvconf ] && give_back_resolv_conf
  [ -n "$guarded" ] && nft delete table inet nebula_vpn 2>/dev/null
  rm -f "$run_config" "$wg_config" "$bridge_config"
  child=""; bridge_child=""; routed=""; created=""; dns_mode=""; guarded=""
}

cleanup() {
  if [ -n "$held" ]; then
    # Not counting itself: a later session may hold too, and the table is its
    # block then.
    rm -f "$OUT/held"
    someone_holds || nft delete table inet nebula_hold 2>/dev/null
  else
    undo_tunnel
    [ -n "$blocking" ] && nft delete table inet nebula_killswitch 2>/dev/null
  fi
  # systemd-resolved forgets the interface's DNS when the interface goes.
  touch "$OUT/stopped"
}
trap cleanup EXIT
trap 'exit 0' INT HUP
# pkexec has the system send TERM once the app that asked for it is gone. If
# it crashed the block stays, so that one is passed over. Any other ends the
# session: a shutdown must not wait for this.
orphaned=""
asked_to_end() {
  # This can come while the app is still dying, and it then looks alive.
  if [ -n "$blocking" ] && [ -z "$orphaned" ]; then
    for _ in $(seq 1 20); do
      { [ -e "$STATE/stop" ] || ! owner_alive; } && break
      sleep 0.1
    done
  fi
  [ -n "$blocking" ] && [ -z "$orphaned" ] && [ ! -e "$STATE/stop" ] && ! owner_alive \
    && [ "$(timeout 2 systemctl is-system-running 2>/dev/null)" != stopping ] || exit 0
  orphaned=1
}
trap asked_to_end TERM

# The config is read once, here. Hysteria reads its format from the name.
suffix=.json
[ "$engine_name" = hysteria ] && suffix=.yaml
run_config="$(mktemp --suffix="$suffix" /run/nebula-vpn-XXXXXX)" || fail "Linux could not prepare the VPN configuration."
cat "$CONFIG" > "$run_config"

# --- one session at a time ----------------------------------------------
# The lock is held until this helper exits, however it exits: the kernel
# drops it even for one killed outright. So with the lock taken, any
# interface, rules, routes or tables of this tunnel are left over, and are
# removed: they would refuse this session's ("File exists").
if command -v flock > /dev/null 2>&1; then
  exec 9> /run/nebula-vpn.lock
  flock -w 15 9 || fail "Linux is still closing the previous VPN connection. Try again in a moment."
  drop_interface_rules
  ip link del "$DEV" 2>/dev/null
  for v in -4 -6; do
    for p in 8999 9000 9001; do
      while ip "$v" rule del priority "$p" 2>/dev/null; do :; done
    done
    ip "$v" route flush table "$TABLE" 2>/dev/null
  done
  nft delete table inet nebula_vpn 2>/dev/null
  nft delete table inet nebula_killswitch 2>/dev/null
  someone_holds || nft delete table inet nebula_hold 2>/dev/null
  give_back_resolv_conf
else
  drop_interface_rules
fi
# The engine runs as the person, with one right more: managing the network,
# to open the tunnel's interface and mark its sockets. Never as root: the
# config is the person's, and Xray writes files wherever its config says. It
# ends with this helper, however the helper ends, and does not inherit the
# lock.
as_person="setpriv --reuid $owner_uid --regid $(id -g "$owner_uid") --init-groups --inh-caps=-all,+net_admin --ambient-caps=-all,+net_admin --pdeathsig KILL --"

# --- the interface ------------------------------------------------------
start_xray() {
  # pkexec starts in root's home: the geo files are found beside the engine.
  XRAY_LOCATION_ASSET="$(dirname "$ENGINE")" $as_person "$ENGINE" run -format=json -c "$run_config" > "$OUT/engine.out" 2> "$OUT/engine.err" 9>&- &
}

start_hysteria() {
  # Its TUN gives itself its address; the routes are the helper's.
  $as_person "$ENGINE" client -c "$run_config" > "$OUT/engine.out" 2> "$OUT/engine.err" 9>&- &
}
start_bridge() {
  $as_person "$ENGINE" run -format=json -c "$bridge_config" > "$OUT/bridge.out" 2> "$OUT/bridge.err" 9>&- &
  bridge_child=$!
}

# Waits for the interface of the engine in $child and brings it up.
interface_up() {
  printf '%s' "$child" > "$OUT/xray.pid"
  for _ in $(seq 1 400); do
    ip link show "$DEV" > /dev/null 2>&1 && break
    kill -0 "$child" 2>/dev/null || fail "Linux could not connect to the VPN server."
    sleep 0.05
  done
  ip link show "$DEV" > /dev/null 2>&1 || fail "Linux did not create the Nebula VPN interface."
  if [ "$engine_name" = xray ]; then
    ip addr add 172.19.0.1/30 dev "$DEV" || fail "Linux could not configure the VPN interface."
    ip -6 addr add fd00:19::1/64 dev "$DEV" 2>/dev/null
  fi
  ip link set "$DEV" up || fail "Linux could not configure the VPN interface."
}

# The tunnel's routes; they go whenever its interface does.
add_routes() {
  v6=""
  for r in $routes; do
    if [[ "$r" == *:* ]]; then
      ip -6 route add "$r" dev "$DEV" table "$TABLE" 2>/dev/null && v6=1
    else
      ip route add "$r" dev "$DEV" table "$TABLE" || fail "Linux could not configure the VPN routes."
    fi
  done
}
if [ "$ENGINE" = wireguard ]; then
  addresses=""; routes=""
  while IFS='=' read -r key value; do
    key="$(printf '%s' "$key" | tr -d '[:space:]' | tr 'A-Z' 'a-z')"
    value="$(printf '%s' "$value" | tr -d '[:space:]')"
    case "$key" in
      address) addresses="$addresses ${value//,/ }" ;;
      allowedips) routes="$routes ${value//,/ }" ;;
    esac
  done < "$run_config"
  for a in $addresses $routes; do
    [[ "$a" =~ ^[0-9a-fA-F:.]+/[0-9]{1,3}$ ]] || fail "Linux refused a WireGuard address that is not an address."
  done
  [ -n "$addresses" ] && [ -n "$routes" ] || fail "Linux refused an incomplete WireGuard configuration."
  # What `wg` reads: the config without the keys only wg-quick knows.
  wg_config="$(mktemp /run/nebula-vpn-XXXXXX)" || fail "Linux could not prepare the VPN configuration."
  grep -Eiv '^[[:space:]]*(Address|DNS|MTU|Table|PreUp|PostUp|PreDown|PostDown|SaveConfig|ExcludedApplications)[[:space:]]*=' "$run_config" > "$wg_config"
  ip link add "$DEV" type wireguard || fail "Linux could not create the WireGuard interface. The kernel may lack WireGuard."
  created=1
  wg setconf "$DEV" "$wg_config" || fail "Linux could not apply the WireGuard configuration."
  wg set "$DEV" fwmark "$MARK" || fail "Linux could not apply the WireGuard configuration."
  for a in $addresses; do
    ip addr add "$a" dev "$DEV" || fail "Linux could not configure the VPN interface."
  done
  ip link set "$DEV" mtu 1420 up || fail "Linux could not configure the VPN interface."
  # The helper stands in for the engine: the kernel runs WireGuard.
  printf '%s' "$$" > "$OUT/xray.pid"
else
  routes="0.0.0.0/0 ::/0"
  if [ "$engine_name" = hysteria ]; then
    # Hysteria cannot mark its socket, so the server's own address -- the
    # one the app pinned on the server line -- is kept out by a rule.
    server_ip="$(sed -n -e 's/^server:[[:space:]]*\([0-9.]*\):[0-9,-]*[[:space:]]*$/\1/p' -e 's/^server:[[:space:]]*"\[\([0-9a-fA-F:.]*\)\]:[0-9,-]*"[[:space:]]*$/\1/p' "$run_config" | head -1)"
    is_address "$server_ip" || fail "Linux refused a VPN server that is not an address."
    chown "$owner_uid" "$run_config"
    start_hysteria
  else
    chown "$owner_uid" "$run_config"
    if [ -n "$BRIDGE" ]; then
      bridge_config="$(mktemp --suffix=.json /run/nebula-vpn-XXXXXX)" || fail "Linux could not prepare the VPN configuration."
      cat "$BRIDGE" > "$bridge_config"
      chown "$owner_uid" "$bridge_config"
      start_bridge
    fi
    start_xray
  fi
  child=$!
  interface_up
fi

# --- routes -------------------------------------------------------------
if [ -n "$routes" ]; then
  routed=1
  if [ -n "$server_ip" ]; then
    around add "$server_ip" || fail "Linux could not configure the VPN routes."
  fi
  for b in ${BYPASS//,/ }; do
    around add "$b" || fail "Linux could not configure the VPN routes."
  done
  add_routes
  # What is left while the engine is swapped: refused, rather than sent out
  # around the tunnel. Only where the tunnel takes everything anyway.
  if [ "$engine_name" = xray ]; then
    ip route add unreachable default metric 4096 table "$TABLE" 2>/dev/null
    ip -6 route add unreachable default metric 4096 table "$TABLE" 2>/dev/null
  fi
  # A tunnel without IPv6 still takes it: unreachable, rather than around it.
  [ -z "$v6" ] && ip -6 route add unreachable default table "$TABLE" 2>/dev/null && v6=1
  ip rule add table main suppress_prefixlength 0 priority 9000 || fail "Linux could not configure the VPN routes."
  ip rule add not fwmark "$MARK" table "$TABLE" priority 9001 || fail "Linux could not configure the VPN routes."
  if [ -n "$v6" ]; then
    ip -6 rule add table main suppress_prefixlength 0 priority 9000 2>/dev/null
    ip -6 rule add not fwmark "$MARK" table "$TABLE" priority 9001 2>/dev/null
  fi
fi

# --- DNS ----------------------------------------------------------------
resolved_dns() {
  resolvectl dns "$DEV" ${DNS//,/ } && resolvectl domain "$DEV" '~.' \
    && resolvectl default-route "$DEV" yes 2>/dev/null
}
# systemd-resolved only decides lookups when resolv.conf is its stub; WSL and
# some distros run it beside a resolv.conf of their own.
if command -v resolvectl > /dev/null 2>&1 \
  && systemctl is-active --quiet systemd-resolved 2>/dev/null \
  && grep -q '^nameserver 127\.0\.0\.53' /etc/resolv.conf 2>/dev/null; then
  dns_mode=resolved
  resolved_dns
else
  dns_mode=resolvconf
fi
# Whatever manages resolv.conf (NetworkManager on a network change, WSL when
# a session starts -- measured) may write it again mid-session, which would
# send lookups around the tunnel. Its version becomes the one put back at
# the end, and the tunnel's goes back in. A symlinked resolv.conf belongs to
# that manager: the link is set aside and put back, never written through.
claim_resolv_conf() {
  is_our_conf && return
  rm -f "$KEPT"
  if [ -e "$CONF" ] || [ -L "$CONF" ]; then
    cp -P --preserve=all "$CONF" "$KEPT" || return
    [ -L "$CONF" ] && rm -f "$CONF"
  fi
  write_resolv_conf
}
write_resolv_conf() {
  { echo "$CONF_MARK"; for d in ${DNS//,/ }; do echo "nameserver $d"; done; } > "$CONF"
}
[ "$dns_mode" = resolvconf ] && claim_resolv_conf

# Until the line above runs again, a rewritten resolv.conf names another
# resolver -- WSL's sits on the loopback, where no route reaches. So while
# the tunnel is up, DNS may only go to the tunnel's resolvers (and the
# systemd-resolved stub, which forwards to them); the engines' own marked
# traffic is theirs. Without nftables this guard is skipped.
guard_dns() {
  local v4="" v6="" v6_line="" d
  for d in ${DNS//,/ } ${BYPASS//,/ } 127.0.0.53; do
    if [[ "$d" == *:* ]]; then v6="$v6${v6:+, }$d"; else v4="$v4${v4:+, }$d"; fi
  done
  [ -n "$v6" ] && v6_line="ip6 daddr { $v6 } accept"
  # In one step, so there is no moment without it when it is replaced.
  nft -f - <<NFT
table inet nebula_vpn
delete table inet nebula_vpn
table inet nebula_vpn {
  chain output {
    type filter hook output priority 0; policy accept;
    meta mark $MARK accept
    ip daddr { $v4 } accept
    $v6_line
    udp dport 53 drop
    tcp dport 53 drop
  }
}
NFT
}
command -v nft > /dev/null 2>&1 && guard_dns && guarded=1

# The kill switch: while the session lasts -- the tunnel up, or gone and
# waiting for the app to reconnect or disconnect -- nothing leaves except
# through the tunnel, the engines' own (marked) traffic, the server's
# address (Hysteria cannot mark its socket), the local network and DHCP.
# No lookup to the local network either: the router would send it on.
block_table() {
  local a kind lines=""
  for a in ${2//,/ }; do
    if [[ "$a" == *:* ]]; then kind=ip6; else kind=ip; fi
    lines="$lines$kind daddr $a accept
"
  done
  cat <<NFT
table inet $1
delete table inet $1
table inet $1 {
  chain output {
    type filter hook output priority 0; policy drop;
    oif "lo" accept
    meta mark $MARK accept
    oifname "$DEV" accept
    $lines
    udp dport 53 drop
    tcp dport 53 drop
    ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 224.0.0.0/4, 255.255.255.255 } accept
    ip6 daddr { fe80::/10, ff00::/8 } accept
    udp dport { 67, 68 } accept
  }
}
NFT
}
if [ "$KILL" = 1 ]; then
  block_table nebula_killswitch "$server_ip,$ALLOW" | nft -f - || fail "Linux could not turn on the kill switch."
  blocking=1
  touch "$OUT/blocking"
fi

# Leaves nothing of the session but its block, until the app asks for the
# end: after a tunnel that died, while the app connects anew, and after an app
# that crashed or was killed. Opened again, the app finds it by the file
# "held". One that quits asks for the end first.
# The block moves to a table of its own, in one step, and the lock goes: the
# next session comes up beside it, with its own block, before this one ends.
# To get there the app names the addresses it has to reach in allow-N.
say_held() {
  local me=$BASHPID
  echo "$me $(awk '{print $22}' "/proc/$me/stat")" > "$OUT/held"
}
hold_block() {
  local n=1 allow a count
  if ! { block_table nebula_hold ""; echo "delete table inet nebula_killswitch"; } | nft -f -; then
    # The block as it was, then, with all that goes with it.
    while [ ! -e "$STATE/stop" ] && signed_in; do sleep 0.5; done
    return
  fi
  held=1
  undo_tunnel
  exec 9>&-
  say_held
  while [ ! -e "$STATE/stop" ] && signed_in && block_there; do
    if [ -e "$STATE/allow-$n" ]; then
      allow="$(timeout 5 $as_person head -c 8000 "$STATE/allow-$n" 2>/dev/null)"
      count=0
      for a in ${allow//,/ }; do
        is_address "$a" && count=$((count + 1)) || count=999
      done
      [ "$count" -le 128 ] && block_table nebula_hold "$allow" | nft -f - && touch "$OUT/allowed-$n"
      n=$((n + 1))
    fi
    touch "$OUT"  # kept from the sweep of old sessions' folders
    sleep 0.2
  done
}

# A tunnel that dies: without the kill switch the session ends and the
# routes go; with it, the block stays.
tunnel_lost() {
  printf '%s' "$1" > "$OUT/runtime.error"
  [ -n "$blocking" ] && hold_block
  exit 1
}

# Should this helper be ended outright, a copy of it is left to undo the
# session: its DNS guard would go on refusing every other resolver. With the
# kill switch on, the block stays until the app asks, as in tunnel_lost.
(
  exec 9>&-
  while kill -0 "$$" 2>/dev/null; do sleep 0.5; done
  rm -f "$OUT/restarting"
  [ -e "$OUT/stopped" ] && exit 0
  if [ -e "$OUT/held" ]; then
    # It had only the block left, and the rest may be the next session's.
    held=1
    say_held
    while [ ! -e "$STATE/stop" ] && signed_in && block_there; do touch "$OUT"; sleep 0.5; done
    cleanup
    exit 0
  fi
  # A new session already under way removes what is left itself.
  if command -v flock > /dev/null 2>&1; then
    exec 9> /run/nebula-vpn.lock
    flock -w 2 9 || exit 0
  fi
  # The one running now, which a swap may have started. At once, not after
  # the wait below: by then its pid may be another process's.
  [ -n "$child" ] && child="$(cat "$OUT/xray.pid" 2>/dev/null)"
  if [ -n "$child" ]; then
    kill "$child" 2>/dev/null
    child=""
    drop_interface_rules
  fi
  [ -n "$blocking" ] && hold_block
  cleanup
) > /dev/null 2>&1 &

# This computer's address on the way out, as the engine's marked traffic
# takes it; empty while there is no network. Nothing is sent to look it up.
outside_address() {
  ip -4 route get 1.1.1.1 mark "$MARK" 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p'
}
outside="$(outside_address)"

# Swaps the engine for one with the config next-N.json and the DNS servers
# in dns-N; the kill switch, the DNS guard and the routing rules stay. Read
# as the person: a link put there would otherwise hand them a file only root
# may read.
swap_engine() {
  local dns
  dns="$(timeout 5 $as_person head -c 2000 "$STATE/dns-$1" 2>/dev/null)"
  [ -n "$dns" ] && are_addresses "$dns" || return
  swapping=1
  if timeout 5 $as_person cat "$STATE/next-$1.json" > "$run_config" 2>/dev/null && [ -s "$run_config" ]; then
    kill "$child" 2>/dev/null
    for _ in $(seq 1 40); do kill -0 "$child" 2>/dev/null || break; sleep 0.05; done
    kill -9 "$child" 2>/dev/null
    wait "$child" 2>/dev/null
    for _ in $(seq 1 40); do ip link show "$DEV" > /dev/null 2>&1 || break; sleep 0.05; done
    start_xray
    child=$!
    interface_up
    add_routes
    if [ "$dns" != "$DNS" ]; then
      DNS="$dns"
      [ -n "$guarded" ] && guard_dns
      [ "$dns_mode" = resolvconf ] && write_resolv_conf
    fi
    [ "$dns_mode" = resolved ] && resolved_dns
    touch "$OUT/swapped-$1"
  fi
  swapping=""
}

engine_alive() {
  kill -0 "$child" 2>/dev/null && { [ -z "$bridge_child" ] || kill -0 "$bridge_child" 2>/dev/null; }
}
asked_or_alone() { [ -e "$STATE/stop" ] || [ -e "$STATE/hold" ] || ! owner_alive; }

# Starts an engine that died again, with the config it ran, behind the same
# kill switch, DNS guard and rules. Three tries, counted anew once one has
# run for five minutes: one that keeps dying is not kept going. Returns with
# it up or when the session is to end; else the tunnel is lost.
restarts=0
up_since=$SECONDS
restart_engine() {
  local pauses=(0 5 15) end
  [ $((SECONDS - up_since)) -ge 300 ] && restarts=0
  touch "$OUT/restarting"
  while [ "$restarts" -lt 3 ] && [ ! -e "$STATE/no-restart" ]; do
    end=$((SECONDS + pauses[restarts]))
    while [ "$SECONDS" -lt "$end" ]; do
      asked_or_alone && return
      sleep 0.25
    done
    asked_or_alone && return
    restarts=$((restarts + 1))
    kill -9 "$child" $bridge_child 2>/dev/null
    wait "$child" $bridge_child 2>/dev/null
    drop_interface_rules
    for _ in $(seq 1 40); do ip link show "$DEV" > /dev/null 2>&1 || break; sleep 0.05; done
    [ -n "$bridge_child" ] && start_bridge
    if [ "$engine_name" = xray ]; then start_xray; else start_hysteria; fi
    child=$!
    printf '%s' "$child" > "$OUT/xray.pid"
    for _ in $(seq 1 400); do
      { ip link show "$DEV" > /dev/null 2>&1 || ! engine_alive || asked_or_alone; } && break
      sleep 0.05
    done
    if engine_alive && ip link show "$DEV" > /dev/null 2>&1; then
      swapping=1
      interface_up
      add_routes
      [ "$dns_mode" = resolved ] && resolved_dns
      swapping=""
      up_since=$SECONDS
      rm -f "$OUT/restarting"
      return
    fi
  done
  rm -f "$OUT/restarting"
  tunnel_lost "The VPN engine stopped."
}

swaps=1
touch "$OUT/routes-ready"
while true; do
  [ -e "$STATE/stop" ] && exit 0
  if [ -e "$STATE/hold" ] || ! owner_alive; then
    # An app that quit has asked for the end; it may have come just now.
    [ -e "$STATE/stop" ] && exit 0
    [ -n "$blocking" ] && hold_block
    exit 0
  fi
  if [ -e "$STATE/swap-$swaps" ] && [ "$engine_name" = xray ]; then
    swap_engine "$swaps"
    swaps=$((swaps + 1))
  fi
  # On another network, a connection from the old address is dead, but Linux
  # keeps it: transports that share one got nothing through until it timed
  # out (31 s, measured). Ended here, the engine opens a new one at once.
  # A kernel that cannot end them leaves it at that.
  now_outside="$(outside_address)"
  if [ -n "$now_outside" ] && [ "$now_outside" != "$outside" ]; then
    [ -n "$outside" ] && ss -K src "$outside" fwmark = "$MARK" > /dev/null 2>&1
    outside="$now_outside"
  fi
  [ "$dns_mode" = resolvconf ] && claim_resolv_conf
  if [ -n "$child" ]; then
    engine_alive || restart_engine
  else
    if ! ip link show "$DEV" > /dev/null 2>&1; then
      tunnel_lost "The VPN interface went away."
    fi
    # Only root may read it; the app needs it to tell a live tunnel.
    wg show "$DEV" latest-handshakes 2>/dev/null | awk '{print $2; exit}' > "$OUT/handshake"
  fi
  sleep 0.5
done
''';

/// Whether the tunnel's interface exists and is up.
Future<bool> linuxTunnelUp() async {
  try {
    final String state = await File(
      '/sys/class/net/$linuxTunnelInterface/operstate',
    ).readAsString();
    // A TUN or WireGuard interface reports "unknown" when up: it has no
    // carrier to sense.
    return state.trim() == 'up' || state.trim() == 'unknown';
  } on FileSystemException {
    return false;
  }
}

/// The tunnel interface's byte counters, from sysfs.
Future<TunnelTraffic?> linuxTunnelTraffic() async {
  try {
    const String base = '/sys/class/net/$linuxTunnelInterface/statistics';
    final int rx = int.parse(
      (await File('$base/rx_bytes').readAsString()).trim(),
    );
    final int tx = int.parse(
      (await File('$base/tx_bytes').readAsString()).trim(),
    );
    return TunnelTraffic(rxBytes: rx, txBytes: tx);
  } on Object {
    return null;
  }
}

/// A folder only this user can enter: it holds a credential.
Future<Directory> linuxPrivateTemp(String prefix) async {
  final Directory dir = await Directory.systemTemp.createTemp(prefix);
  killSwitchBlock.began(dir.path);
  await Process.run('chmod', <String>['700', dir.path]);
  return dir;
}

/// Starts the root helper through pkexec for [engine] -- the bundled
/// xray's path, or [linuxWireGuardEngine] -- with [config], which must sit
/// in a folder from [linuxPrivateTemp], and returns once its routes are up.
/// Throws with a message for the person when they are not.
Future<void> startLinuxVpnHelper({
  required String engine,
  required File config,
  required List<String> dnsServers,
  bool killSwitch = false,
  List<String> bypass = const <String>[],
  List<String> killSwitchAllows = const <String>[],
  File? bridge,
}) async {
  final Directory state = config.parent;
  final String run =
      engine != linuxWireGuardEngine &&
          Platform.environment.containsKey('APPIMAGE')
      ? await _copyOutOfAppImage(engine, state)
      : engine;
  // The installed app's helper, whose prompt names Nebula VPN; a portable
  // folder brings its own copy.
  final bool installed =
      (engine == linuxInstalledEngine ||
          Platform.resolvedExecutable.startsWith('/opt/nebula-vpn/')) &&
      await File(linuxInstalledHelper).exists();
  final List<String> command;
  if (installed) {
    command = <String>[linuxInstalledHelper];
  } else {
    final File script = File('${state.path}/supervisor.sh');
    await script.writeAsString(linuxVpnSupervisorScript);
    command = <String>['/bin/bash', script.path];
  }
  final Process helper;
  try {
    // Not detached: its exit code says whether the prompt was dismissed.
    // The helper outlives the app regardless and ends the session itself
    // when the app is gone.
    helper = await Process.start('pkexec', <String>[
      ...command,
      run,
      config.path,
      state.path,
      '$pid',
      await _processStartTime(pid),
      dnsServers.join(','),
      if (killSwitch) '1' else '0',
      bypass.join(','),
      killSwitchAllows.join(','),
      if (bridge != null) bridge.path,
    ]);
  } on ProcessException {
    throw StateError(
      'Linux needs pkexec (polkit) to start the VPN. Install polkit.',
    );
  }
  bool helperExited = false;
  unawaited(helper.exitCode.then((_) => helperExited = true));
  unawaited(helper.stdout.drain<void>());
  unawaited(helper.stderr.drain<void>());

  final String out = linuxSessionOutputs(state.path);
  debugLog('engine log: $out/engine.err (kept a day)');
  // Up to two minutes: the password prompt is in front of the person.
  final DateTime deadline = DateTime.now().add(const Duration(minutes: 2));
  while (DateTime.now().isBefore(deadline)) {
    final File failure = File('$out/startup.error');
    if (await failure.exists()) {
      final String message = (await failure.readAsString()).trim();
      throw StateError(
        message.startsWith('Linux ')
            ? message
            : 'Linux could not configure the VPN tunnel.',
      );
    }
    if (await File('$out/routes-ready').exists() && await linuxTunnelUp()) {
      return;
    }
    // pkexec ended before the helper said anything: the prompt was
    // dismissed or the password refused. Nothing is running.
    if (helperExited && !await failure.exists()) {
      throw StateError('Linux VPN permission was not granted.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
  // Still waiting on the prompt: end that pkexec, or every retry left one
  // more behind (four seen where no prompt could show). The helper has not
  // started when its engine has no pid yet.
  final bool started = await File('$out/xray.pid').exists();
  if (!started) {
    helper.kill();
    throw StateError(
      'Linux did not ask for the administrator password. If no password '
      'window appeared, this desktop runs no polkit authentication agent '
      '(full desktops start one; some minimal ones and WSL do not).',
    );
  }
  throw StateError('Linux did not finish configuring the VPN routes.');
}

/// Whether the helper of [state] is starting an engine that died again.
Future<bool> linuxEngineRestarting(Directory? state) async =>
    state != null &&
    await File('${linuxSessionOutputs(state.path)}/restarting').exists();

/// Has the helper of [state] run its xray with [config] instead, for the
/// [number]th time (from 1), and the system ask [dnsServers]. Its kill switch, DNS guard and rules stay all
/// along. False when it did not: the session is then to be started over.
Future<bool> swapLinuxVpnEngine(
  Directory state,
  int number,
  String config,
  List<String> dnsServers,
) async {
  final String out = linuxSessionOutputs(state.path);
  await File('${state.path}/next-$number.json').writeAsString(config);
  await File('${state.path}/dns-$number').writeAsString(dnsServers.join(','));
  await File('${state.path}/swap-$number').create();
  for (int i = 0; i < 100; i++) {
    if (await File('$out/swapped-$number').exists()) {
      return true;
    }
    if (await File('$out/runtime.error').exists() ||
        await File('$out/stopped').exists()) {
      return false;
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  return false;
}

/// Whether the helper of [state], started with the kill switch, has finished
/// setting up and not yet undone it: its block is then in place, whether or
/// not the tunnel is.
Future<bool> linuxHelperBlocking(Directory? state) async {
  if (state == null) {
    return false;
  }
  final String out = linuxSessionOutputs(state.path);
  return await File('$out/routes-ready').exists() &&
      !await File('$out/stopped').exists();
}

/// Ends the session of [state], and with [KillSwitchBlock.keep] all of it but
/// the block it has up.
Future<void> endLinuxVpnSession(
  Directory state, {
  required bool killSwitch,
}) async {
  if (killSwitch && killSwitchBlock.keep && await linuxHelperBlocking(state)) {
    final String out = linuxSessionOutputs(state.path);
    await File('${state.path}/hold').create();
    for (int i = 0; i < 60; i++) {
      if (await File('$out/held').exists()) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    // Held or not yet: as long as it has not stopped, it blocks.
    if (await linuxHelperBlocking(state)) {
      await killSwitchBlock.hand(_LinuxHeldSession(state));
      return;
    }
  }
  await stopLinuxVpnHelper(state);
}

/// The session of [name], whose helper holds the block of an app that ended
/// without asking for its end. Null when it holds none.
Future<HeldSession?> linuxLeftSession(String name) async {
  final String state = '${Directory.systemTemp.path}/$name';
  final Directory out = Directory(linuxSessionOutputs(state));
  Future<bool> says(String file) => File('${out.path}/$file').exists();
  for (int i = 0; i < 40; i++) {
    if (!await says('blocking') || await says('stopped')) {
      return null;
    }
    if (await says('held')) {
      final List<String> helper = (await File(
        '${out.path}/held',
      ).readAsString()).trim().split(' ');
      try {
        if (await _processStartTime(int.parse(helper.first)) == helper.last) {
          return _LinuxHeldSession(
            Directory(state),
            await answersIn(out, 'allowed-'),
          );
        }
      } on Object {
        // Gone, or not written to the end yet.
      }
    }
    // The helper looks twice a second whether the app is there.
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
  return null;
}

class _LinuxHeldSession implements HeldSession {
  _LinuxHeldSession(this._state, [this._asked = 0]);

  final Directory _state;

  /// The number of the last request, which the helper counts on from.
  int _asked;

  @override
  // Lookups go to an allowed address with everything else.
  Future<void> allow(List<String> addresses, {bool dns = false}) async {
    final String name = 'allow-${++_asked}';
    final File ask = File('${_state.path}/$name.new');
    await ask.writeAsString(addresses.join(','), flush: true);
    await ask.rename('${_state.path}/$name');
    final File done = File(
      '${linuxSessionOutputs(_state.path)}/allowed-$_asked',
    );
    for (int i = 0; i < 50 && !await done.exists(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  @override
  Future<bool> end() async {
    await stopLinuxVpnHelper(_state);
    return !await linuxHelperBlocking(_state);
  }
}

/// Asks the helper of [state] to undo everything, waits for it, and
/// removes the folder.
Future<void> stopLinuxVpnHelper(Directory state) async {
  if (!await state.exists()) {
    return;
  }
  final String out = linuxSessionOutputs(state.path);
  if (await File('$out/xray.pid').exists()) {
    await File('${state.path}/stop').create();
    for (int i = 0; i < 40; i++) {
      if (await File('$out/stopped').exists()) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }
  try {
    await state.delete(recursive: true);
  } on FileSystemException {
    // Swept at the next start (see windows_temp_sweep.dart's rules).
  }
}

/// WireGuard's latest handshake as the helper of [state] last saw it: the
/// Unix epoch while there has been none, null when it has not said.
Future<DateTime?> linuxWireGuardHandshake(Directory state) async {
  try {
    final int? seconds = int.tryParse(
      (await File(
        '${linuxSessionOutputs(state.path)}/handshake',
      ).readAsString()).trim(),
    );
    return seconds == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true);
  } on FileSystemException {
    return null;
  }
}

/// An AppImage runs from a FUSE mount that even root may not read, so the
/// helper could not start an engine there: it goes into this session's
/// folder first, with xray's geo files.
Future<String> _copyOutOfAppImage(String engine, Directory state) async {
  final String folder = engine.substring(0, engine.lastIndexOf('/'));
  final String name = engine.substring(engine.lastIndexOf('/') + 1);
  final Directory copy = await Directory('${state.path}/runtime').create();
  for (final String file in <String>[
    name,
    if (name == 'xray') ...<String>['geoip.dat', 'geosite.dat'],
  ]) {
    await File('$folder/$file').copy('${copy.path}/$file');
  }
  await Process.run('chmod', <String>['755', '${copy.path}/$name']);
  return '${copy.path}/$name';
}

/// The start time /proc reports for [processId] (field 22), which the
/// helper compares so a reused pid does not pass for this app.
Future<String> _processStartTime(int processId) async {
  final String stat = await File('/proc/$processId/stat').readAsString();
  // Fields after the command name, which may itself contain spaces.
  final List<String> rest = stat
      .substring(stat.lastIndexOf(')') + 2)
      .split(' ');
  return rest[19];
}
