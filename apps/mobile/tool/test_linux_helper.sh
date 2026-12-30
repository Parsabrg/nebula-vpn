#!/bin/bash
# Runs the Linux root helper (linux_vpn_supervisor.dart) for real, in a
# network namespace of its own so this machine's routes are never touched,
# with a stand-in engine that holds the TUN as xray does. Checks that:
#   - a helper killed outright, with no chance to clean up, leaves nothing;
#   - with the kill switch on, its block stays until the app asks;
#   - the next session starts over what is left when even that is killed;
#   - a session refuses to start while another helper still runs;
#   - a session gives way to the next one, or to one that fails, with its
#     block in place throughout;
#   - an engine swapped mid-session leaves no moment outside the tunnel;
#   - an engine that dies is started again, three times, behind the same block;
#   - the engine runs as the person, with one right more, never as root;
#   - a stop undoes everything.
# Needs root, python3, iproute2, nftables and /dev/net/tun.
#   sudo bash tool/test_linux_helper.sh     (from apps/mobile)
set -u
[ "$(id -u)" = 0 ] || { echo "run as root"; exit 1; }
command -v nft > /dev/null || { echo "needs nftables"; exit 1; }
cd "$(dirname "$0")/.." || exit 1
NS=nebula-helper-test
W=$(mktemp -d)
chmod 755 "$W"  # the engine runs as the person, who must reach it
PERSON=$(id -u nobody)
OWNER=""
# Where resolv.conf is a link or a plain file (not systemd-resolved's stub),
# the helper rewrites the real one, namespace or not: it is put back at the end.
resolv_link=$(readlink /etc/resolv.conf)
cp /etc/resolv.conf "$W/resolv.conf"
fail() { echo "FAIL: $*"; exit 1; }
finish() {
  ip netns pids "$NS" 2>/dev/null | xargs -r kill -9 2>/dev/null
  ip netns del "$NS" 2>/dev/null
  if [ -n "$resolv_link" ]; then ln -sfn "$resolv_link" /etc/resolv.conf; else cat "$W/resolv.conf" > /etc/resolv.conf; fi
  rm -f /etc/resolv.conf.before-nebula-vpn
  rm -rf "/etc/netns/$NS" "$W" /run/nebula-vpn-out/nebula-tun-a /run/nebula-vpn-out/nebula-tun-b
  [ -n "$OWNER" ] && kill "$OWNER" 2>/dev/null
}
trap finish EXIT

python3 - lib/core/xray/linux_vpn_supervisor.dart "$W/helper.sh" <<'PY' || fail "no helper script in the Dart source"
import re, sys
source = open(sys.argv[1], encoding='utf-8').read()
script = re.search(r"const String linuxVpnSupervisorScript = r'''(.*?)''';", source, re.S).group(1)
open(sys.argv[2], 'w', encoding='utf-8').write(script.replace('\r', ''))  # a Windows checkout's CRs
PY
mkdir "$W/engine"
cat > "$W/engine/xray" <<'PY'
#!/usr/bin/env python3
import fcntl, os, struct, sys, time
if os.path.exists(os.path.dirname(os.path.abspath(__file__)) + '/broken'):
    sys.exit(1)
open(sys.argv[-1]).read()  # its config, which it must be able to read
time.sleep(0.4)  # as long as xray takes, for a gap to show
tun = os.open('/dev/net/tun', os.O_RDWR)
fcntl.ioctl(tun, 0x400454ca, struct.pack('16sH', b'nebula', 0x0001 | 0x1000))  # TUNSETIFF, IFF_TUN | IFF_NO_PI
time.sleep(600)
PY
chmod 755 "$W/engine/xray"

ip netns add "$NS" || fail "could not add a network namespace"
ip netns exec "$NS" ip link set lo up
# What the helper writes to /etc/resolv.conf lands here, not in this machine's.
mkdir -p "/etc/netns/$NS"
echo "nameserver 192.0.2.53" > "/etc/netns/$NS/resolv.conf"
sleep 600 &
OWNER=$!
START=$(awk '{print $22}' "/proc/$OWNER/stat")
in_ns() { ip netns exec "$NS" "$@"; }
rules() { in_ns ip rule | grep -cE '^900[01]:'; }
# What a session leaves in the namespace, empty when nothing is.
left() {
  in_ns ip link show nebula > /dev/null 2>&1 && echo -n "interface "
  [ "$(rules)" = 0 ] || echo -n "rules "
  in_ns nft list tables | grep -o 'nebula_[a-z]*' | tr '\n' ' '
}
until_stopped() {
  for _ in $(seq 1 40); do [ -e "/run/nebula-vpn-out/nebula-tun-$1/stopped" ] && return 0; sleep 0.25; done
  fail "session $1 did not stop"
}

# Starts a session named $1 in the background, with the kill switch when $2
# is 1; its helper's pid goes to $W/$1.pid.
launch() {
  local state="$W/nebula-tun-$1"
  # The copy an ended helper leaves looks twice a second whether it stopped:
  # not finding that, it takes the lock and holds the block.
  [ -d "/run/nebula-vpn-out/nebula-tun-$1" ] && sleep 1
  rm -rf "$state/stop" "$state/hold" "$state"/allow-* "$W/$1.pid" "/run/nebula-vpn-out/nebula-tun-$1"
  [ -d "$state" ] || install -d -m 700 -o "$PERSON" "$state"
  echo '{"log": {"loglevel": "warning"}}' > "$state/xray.json"
  in_ns env PKEXEC_UID="$PERSON" bash -c 'echo $$ > "$1"; shift; exec /bin/bash "$@"' _ \
    "$W/$1.pid" "$W/helper.sh" "$W/engine/xray" "$state/xray.json" "$state" "$OWNER" "$START" 192.0.2.53 "${2:-0}" \
    > "$W/$1.log" 2>&1 &
}
# Waits for session $1's routes, or fails with what the helper said.
ready() {
  local out=/run/nebula-vpn-out/nebula-tun-$1
  for _ in $(seq 1 80); do
    [ -e "$out/routes-ready" ] && return 0
    [ -e "$out/startup.error" ] && fail "session $1 did not start: $(cat "$out/startup.error")"
    sleep 0.25
  done
  fail "session $1 did not start: $(tail -3 "$W/$1.log")"
}

launch a; ready a
engine=/proc/$(cat /run/nebula-vpn-out/nebula-tun-a/xray.pid)/status
[ "$(awk '/^Uid/ {print $2, $3, $4, $5}' "$engine")" = "$PERSON $PERSON $PERSON $PERSON" ] \
  || fail "the engine does not run as the person: $(grep ^Uid "$engine")"
[ "$(awk '/^CapEff/ {print $2}' "$engine")" = 0000000000001000 ] \
  || fail "the engine has other rights than CAP_NET_ADMIN: $(grep ^CapEff "$engine")"
echo "ok: the engine runs as the person, not as root"
kill -9 "$(cat "$W/a.pid")"
until_stopped a
[ -z "$(left)" ] || fail "a killed helper left: $(left)"
echo "ok: a helper killed outright leaves nothing"

launch a 1; ready a
kill -9 "$(cat "$W/a.pid")"
sleep 3
in_ns nft list tables | grep -q nebula_hold || fail "the kill switch opened when the helper was killed"
touch "$W/nebula-tun-a/stop"
until_stopped a
[ -z "$(left)" ] || fail "a stop after the helper was killed left: $(left)"
echo "ok: the kill switch holds until the app asks"

# The app gone without asking for the end: it crashed, or was killed.
app=$OWNER
# After a second: the copy an ended helper leaves looks twice in one whether
# it is needed, and would take the next session of that name for its own.
new_app() { sleep 1; sleep 600 & OWNER=$!; START=$(awk '{print $22}' "/proc/$OWNER/stat"); }
until_held() {
  for _ in $(seq 1 40); do [ -e "/run/nebula-vpn-out/nebula-tun-$1/held" ] && return 0; sleep 0.25; done
  fail "session $1 did not hold its block"
}
# With what the system then sends a helper pkexec started.
crash() { kill -9 "$OWNER"; kill "$(cat "$W/$1.pid")"; wait "$OWNER" 2>/dev/null; }
new_app; launch a; ready a; crash a; until_stopped a
[ -z "$(left)" ] || fail "an app that crashed with the kill switch off left: $(left)"
new_app; launch a 1; ready a; crash a; until_held a; sleep 2
[ "$(left)" = "nebula_hold " ] || fail "after an app that crashed: $(left)"
kill "$(cat "$W/a.pid")"; until_stopped a
[ -z "$(left)" ] || fail "told to end, as by a shutdown, it left: $(left)"
new_app; launch a 1; ready a; crash a; until_held a
touch "$W/nebula-tun-a/stop"; until_stopped a
[ -z "$(left)" ] || fail "asked for its end after a crash, it left: $(left)"
# Told to end just before the app is gone: a big one takes a moment to die.
new_app; launch a 1; ready a
kill "$(cat "$W/a.pid")"; sleep 0.8; kill -9 "$OWNER"; wait "$OWNER" 2>/dev/null; sleep 3
[ "$(left)" = "nebula_hold " ] || fail "after an app that took a moment to die: $(left)"
touch "$W/nebula-tun-a/stop"; until_stopped a
new_app; launch a 1; ready a; crash a; until_held a
in_ns nft delete table inet nebula_hold; until_stopped a
[ -z "$(left)" ] || fail "with the package removed it left: $(left)"
new_app; launch a 1; ready a; touch "$W/nebula-tun-a/stop"; crash a; until_stopped a
[ -z "$(left)" ] || fail "an app that quit left: $(left)"
# While it connected anew: two sessions are left then, with one block.
new_app; launch a 1; ready a; touch "$W/nebula-tun-a/hold"; until_held a
launch b 1; ready b; crash b; kill "$(cat "$W/a.pid")"; until_held b
touch "$W/nebula-tun-a/stop"; until_stopped a
[ "$(left)" = "nebula_hold " ] || fail "the older of two sessions left took the block: $(left)"
touch "$W/nebula-tun-b/stop"; until_stopped b
[ -z "$(left)" ] || fail "the last session left: $(left)"
rm -rf "$W/nebula-tun-a" "$W/nebula-tun-b"
OWNER=$app; START=$(awk '{print $22}' "/proc/$OWNER/stat")
echo "ok: an app that crashes leaves its kill switch, one that quits does not"

# The helper and the copy that finishes for it, both at once.
launch a; ready a
engine=$(cat /run/nebula-vpn-out/nebula-tun-a/xray.pid)
pkill -9 -f "$W/helper.sh"
sleep 1
kill -0 "$engine" 2> /dev/null && fail "the engine outlived its helper"
[ -n "$(left)" ] || fail "nothing was left to start over: this check proves nothing"
launch b; ready b
[ "$(rules)" = 2 ] || fail "one rule each at 9000 and 9001 expected, found $(rules)"
echo "ok: the next session starts over what is left"

# Another while b runs: it must neither start nor touch b's routes.
launch a
for _ in $(seq 1 100); do [ -e /run/nebula-vpn-out/nebula-tun-a/startup.error ] && break; sleep 0.25; done
grep -q "still closing" /run/nebula-vpn-out/nebula-tun-a/startup.error 2> /dev/null \
  || fail "a session started while another helper ran"
[ "$(rules)" = 2 ] && in_ns ip link show nebula > /dev/null 2>&1 \
  || fail "a refused session changed the running one's routes"
echo "ok: a session refuses to start while another helper runs"

touch "$W/nebula-tun-b/stop"
until_stopped b
[ -z "$(left)" ] || fail "a stop left: $(left)"
echo "ok: a stop undoes everything"

# A changed setting: the engine is swapped, and nothing else goes, not even
# for a moment. The namespace has another way out, for traffic to escape by.
in_ns ip link add way-out type dummy
in_ns ip link set way-out up
in_ns ip route add default dev way-out
launch a 1; ready a
state=$W/nebula-tun-a; out=/run/nebula-vpn-out/nebula-tun-a
( while [ ! -e "$W/watched" ]; do
    in_ns nft list tables | grep -q nebula_killswitch || echo "no kill switch"
    in_ns nft list tables | grep -q nebula_vpn || echo "no DNS guard"
    for to in 203.0.113.9 2001:db8::9; do
      in_ns ip route get "$to" 2> /dev/null | grep -q way-out && echo "$to left outside the tunnel"
    done
  done ) > "$W/escaped" 2>&1 &
watch=$!
for n in 1 2; do
  before=$(cat "$out/xray.pid")
  echo '{"log": {"loglevel": "error"}}' > "$state/next-$n.json"
  echo -n "192.0.2.6$n,2001:db8::53" > "$state/dns-$n"
  chown "$PERSON" "$state/next-$n.json" "$state/dns-$n"
  touch "$state/swap-$n"
  for _ in $(seq 1 80); do [ -e "$out/swapped-$n" ] && break; sleep 0.1; done
  [ -e "$out/swapped-$n" ] || fail "the engine was not swapped: $(cat "$out/runtime.error" 2> /dev/null)"
  [ "$(cat "$out/xray.pid")" != "$before" ] || fail "the engine is still the old one"
  kill -0 "$before" 2> /dev/null && fail "the old engine still runs"
done
in_ns ip route get 203.0.113.9 | grep -q nebula || fail "no route into the tunnel after a swap"
in_ns nft list table inet nebula_vpn | grep -q "192.0.2.62" || fail "the DNS guard still names the old servers"
touch "$W/watched"; wait "$watch"
[ -s "$W/escaped" ] && fail "during a swap: $(sort "$W/escaped" | uniq -c)"
echo "ok: an engine swapped mid-session leaves no moment outside the tunnel"

# An engine that dies: started again with the config of the last swap, the
# kill switch, DNS guard and rules never gone.
new_engine() {
  for _ in $(seq 1 "${2:-60}"); do
    [ ! -e "$out/restarting" ] && [ "$(cat "$out/xray.pid")" != "$1" ] && kill -0 "$(cat "$out/xray.pid")" 2> /dev/null && return 0
    sleep 0.1
  done
  return 1
}
config=$(tr '\0' '\n' < "/proc/$(cat "$out/xray.pid")/cmdline" | tail -1)
rm "$W/watched"; : > "$W/escaped"
( while [ ! -e "$W/watched" ]; do
    in_ns nft list tables | grep -q nebula_killswitch || echo "no kill switch"
    in_ns nft list tables | grep -q nebula_vpn || echo "no DNS guard"
    in_ns ip route get 203.0.113.9 2> /dev/null | grep -q way-out && echo "left outside the tunnel"
  done ) > "$W/escaped" 2>&1 &
watch=$!
before=$(cat "$out/xray.pid"); kill -9 "$before"
new_engine "$before" || fail "a dead engine was not started again: $(cat "$out/runtime.error" 2> /dev/null)"
grep -q '"error"' "$config" || fail "not with the config it ran"
sleep 1; in_ns ip route get 203.0.113.9 | grep -q nebula || fail "no route into the tunnel after a restart"
# Again: after a wait, in which it is said.
before=$(cat "$out/xray.pid"); kill -9 "$before"; sleep 2
[ -e "$out/restarting" ] || fail "a restart under way is not said"
new_engine "$before" 80 || fail "a dead engine was not started a second time"
# The third try does not come up, and there is no fourth.
touch "$W/engine/broken"; kill -9 "$(cat "$out/xray.pid")"
sleep 12; [ -e "$out/runtime.error" ] && fail "it gave up before the third try"
touch "$W/watched"; wait "$watch"
[ -s "$W/escaped" ] && fail "during a restart: $(sort "$W/escaped" | uniq -c)"
until_held a
[ -e "$out/runtime.error" ] || fail "giving up is not said"
[ ! -e "$out/restarting" ] || fail "it gave up and still says it restarts"
[ "$(left)" = "nebula_hold " ] || fail "after giving up: $(left)"
rm "$W/engine/broken"
touch "$state/stop"; until_stopped a
[ -z "$(left)" ] || fail "a stop after giving up left: $(left)"
echo "ok: a dead engine is started again behind the block, and after three tries it is held"

# Asked to end while waiting for the next try: no later one. Forbidden: none.
again() { rm -rf "$state"; sleep 1; launch a "$1"; ready a; }
kill_engine() { kill -9 "$(cat "$out/xray.pid")"; }
again 1; before=$(cat "$out/xray.pid"); kill_engine; new_engine "$before" || fail "not started again"
kill_engine; sleep 1; touch "$state/stop"; until_stopped a; sleep 5
[ -z "$(left)" ] || fail "stopped between two tries, it left: $(left)"
new_app; again 1; before=$(cat "$out/xray.pid"); kill_engine; new_engine "$before" || fail "not started again"
kill_engine; sleep 1; crash a; until_held a; sleep 5
[ "$(left)" = "nebula_hold " ] || fail "an app that crashed between two tries left: $(left)"
touch "$state/stop"; until_stopped a
OWNER=$app; START=$(awk '{print $22}' "/proc/$OWNER/stat")
again 1; touch "$state/no-restart"; kill_engine; until_held a
[ "$(left)" = "nebula_hold " ] || fail "an engine not to be started again: $(left)"
touch "$state/stop"; until_stopped a
again 0; touch "$state/no-restart"; kill_engine; until_stopped a
[ -z "$(left)" ] || fail "without the kill switch a dead engine left: $(left)"
echo "ok: nothing is started again once the app asked for the end, is gone, or forbids it"
rm -rf "$state"; sleep 1; launch a 1; ready a

# A config only root may read, reached through a link: not read, and the
# engine that was running goes on.
echo "root only" > "$W/secret"; chmod 600 "$W/secret"
before=$(cat "$out/xray.pid")
ln -s "$W/secret" "$state/next-1.json"
echo -n 192.0.2.53 > "$state/dns-1"; chown "$PERSON" "$state/dns-1"
touch "$state/swap-1"; sleep 2
[ -e "$out/swapped-1" ] && fail "a file of root's was taken for a config"
kill -0 "$before" 2> /dev/null || fail "a refused config ended the session"
kill -9 "$(cat "$W/a.pid")"; sleep 2
in_ns nft list tables | grep -q nebula_hold || fail "the kill switch opened when the helper was killed after a swap"
touch "$state/stop"
until_stopped a
[ -z "$(left)" ] || fail "a helper killed after a swap left: $(left)"
echo "ok: what a swap cannot read is refused, and a helper killed after one leaves nothing"

# One session after another behind the block. Something sends all along: to an
# address outside, and lookups to the router. What gets past the block is
# counted on its way out.
in_ns ip addr add 192.168.7.2/24 dev way-out
in_ns nft -f - <<'NFT'
table inet watch {
  chain out {
    type filter hook postrouting priority 300;
    oifname "way-out" ip daddr 203.0.113.9 counter
    oifname "way-out" udp dport 53 counter
  }
}
NFT
got_out() { in_ns nft list table inet watch | grep -oE 'packets [0-9]+' | awk '{n += $2} END {print n}'; }
held() {
  touch "$W/nebula-tun-$1/hold"
  for _ in $(seq 1 60); do [ -e "/run/nebula-vpn-out/nebula-tun-$1/held" ] && return 0; sleep 0.1; done
  fail "session $1 did not hold its block"
}
rm -rf "$W/nebula-tun-a" "$W/nebula-tun-b"
in_ns python3 - "$W" <<'PY' &
import os, socket, sys, time
udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
while not os.path.exists(sys.argv[1] + '/sent'):
    for to in (('203.0.113.9', 9), ('192.168.7.1', 53)):
        try: udp.sendto(b'x', to)
        except OSError: pass
    time.sleep(0.01)
PY
sender=$!
in_ns ip neigh add 192.168.7.1 lladdr 02:00:00:00:00:01 dev way-out
sleep 0.5
[ "$(got_out)" -gt 10 ] || fail "nothing gets out with no session: this check proves nothing"
launch a 1; ready a
in_ns nft reset counters > /dev/null
in_ns nft flush chain inet watch out
in_ns nft add rule inet watch out oifname way-out ip daddr 203.0.113.9 counter
in_ns nft add rule inet watch out oifname way-out udp dport 53 counter
held a
in_ns ip link show nebula > /dev/null 2>&1 && fail "a held session kept its interface"
[ "$(rules)" = 0 ] || fail "a held session kept its routes"
sleep 1
touch "$W/engine/broken"
launch b 1
for _ in $(seq 1 80); do [ -e /run/nebula-vpn-out/nebula-tun-b/stopped ] && break; sleep 0.25; done
[ -e /run/nebula-vpn-out/nebula-tun-b/startup.error ] || fail "a broken engine started"
rm "$W/engine/broken"
[ "$(left)" = "nebula_hold " ] || fail "after a connect that failed: $(left)"
sleep 1
launch b 1; ready b
touch "$W/nebula-tun-a/stop"; until_stopped a
[ "$(rules)" = 2 ] && in_ns ip link show nebula > /dev/null 2>&1 || fail "the old session took the new one's routes"
[ "$(in_ns nft list tables | grep -o 'nebula_[a-z]*' | sort | tr '\n' ' ')" = "nebula_killswitch nebula_vpn " ] \
  || fail "the old session took the new one's block: $(left)"
sleep 1
[ "$(got_out)" = 0 ] || fail "$(got_out) packets left outside while one session followed another"
echo "ok: a session gives way to the next, and to one that fails, behind its block"

held b
echo -n "not an address" > "$W/nebula-tun-b/allow-1"; echo -n "203.0.113.9,2001:db8::9" > "$W/nebula-tun-b/allow-2"
chown "$PERSON" "$W/nebula-tun-b/allow-1" "$W/nebula-tun-b/allow-2"
for _ in $(seq 1 40); do [ -e /run/nebula-vpn-out/nebula-tun-b/allowed-2 ] && break; sleep 0.1; done
[ -e /run/nebula-vpn-out/nebula-tun-b/allowed-1 ] && fail "something not an address was let out"
sleep 1
[ "$(got_out)" -gt 10 ] || fail "an address the app asked for was not let out"
[ "$(in_ns nft list table inet watch | grep 'dport 53' | grep -oE 'packets [0-9]+')" = "packets 0" ] || fail "lookups got out with it"
echo "ok: a held block lets out the addresses the app names, and no lookups"
kill -9 "$(cat "$W/b.pid")"; sleep 2
[ "$(left)" = "nebula_hold " ] || fail "a holding helper killed left: $(left)"
launch a 1; ready a
touch "$W/nebula-tun-b/stop"; until_stopped b
in_ns nft list tables | grep -q nebula_killswitch || fail "the copy of the old helper took the new block"
held a
pkill -9 -f "$W/helper.sh"; sleep 1
[ "$(left)" = "nebula_hold " ] || fail "nothing was left to start over: this check proves nothing"
launch b; ready b
in_ns nft list tables | grep -q nebula_hold && fail "a block nobody holds was left in place"
touch "$W/nebula-tun-b/stop"; until_stopped b
[ -z "$(left)" ] || fail "a stop left: $(left)"
echo "ok: a holding helper that is killed is replaced, and then started over"
touch "$W/sent"; wait "$sender"
in_ns nft delete table inet watch
in_ns ip link del way-out

# The computer's own resolv.conf, a plain file naming the very resolver the
# tunnel uses: a stop, and a power cut while connected, must not lose it.
rm -rf "/etc/netns/$NS"
rm -f /etc/resolv.conf
echo "nameserver 192.0.2.53" > /etc/resolv.conf
launch b; ready b
touch "$W/nebula-tun-b/stop"
until_stopped b
[ "$(cat /etc/resolv.conf)" = "nameserver 192.0.2.53" ] \
  || fail "a stop left another resolv.conf: $(cat /etc/resolv.conf)"
launch a; ready a
pkill -9 -f "$W/helper.sh"
sleep 1
grep -q Nebula /etc/resolv.conf || fail "resolv.conf was not the tunnel's: this check proves nothing"
launch b; ready b
touch "$W/nebula-tun-b/stop"
until_stopped b
[ "$(cat /etc/resolv.conf)" = "nameserver 192.0.2.53" ] \
  || fail "resolv.conf was lost with the session that was cut off: $(cat /etc/resolv.conf)"
# Written anew since the cut: that one is right, not the one kept before it.
launch a; ready a
pkill -9 -f "$W/helper.sh"
sleep 1
echo "nameserver 192.0.2.54" > /etc/resolv.conf
launch b; ready b
touch "$W/nebula-tun-b/stop"
until_stopped b
[ "$(cat /etc/resolv.conf)" = "nameserver 192.0.2.54" ] \
  || fail "a newer resolv.conf was replaced by an old one: $(cat /etc/resolv.conf)"
[ ! -e /etc/resolv.conf.before-nebula-vpn ] || fail "the kept resolv.conf was left behind"
echo "ok: the computer's own resolv.conf comes back"
