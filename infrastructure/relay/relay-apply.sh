#!/bin/bash
# Makes this server the relay a relay.env file describes, or no relay when it
# has no ports (docs/runbooks/relay.md). Run as root by install.sh with
# /etc/nebula/relay.env, and by nebula-relay-apply.service with the request
# the VPN agent wrote for the control plane (/var/lib/nebula/relay/relay.env).
# The agent is unprivileged: every value is checked again here, and only
# then copied to /etc/nebula/relay.env, so a rerun of install.sh keeps it.
#
# Forwarded connections are never logged.
set -euo pipefail

SRC=${1:-/etc/nebula/relay.env}
ETC=/etc/nebula
die() { printf 'relay: %s\n' "$*" >&2; exit 1; }
get() { [ -f "$SRC" ] && sed -n "s/^$1=//p" "$SRC" | tail -1; return 0; }

TARGET=$(get NEBULA_RELAY_TARGET)
PORTS=$(get NEBULA_RELAY_PORTS)
CONNTRACK=$(get NEBULA_RELAY_CONNTRACK_MAX)
REPORT_URL=$(get NEBULA_RELAY_REPORT_URL)
REPORT_TOKEN=$(get NEBULA_RELAY_REPORT_TOKEN)

SSH_PORT=$(sshd -T 2>/dev/null | awk '/^port /{p=$2} END{print p}' || true)
SSH_PORT=${SSH_PORT:-22}
WAN=$(ip -4 route show default | awk '{for (i = 1; i < NF; i++) if ($i == "dev") d = $(i + 1)} END {print d}')
[ -n "$WAN" ] || die "no default route to forward on"

CHECK=""
if [ -n "$PORTS" ]; then
  python3 -c 'import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])' "$TARGET" 2>/dev/null \
    || die "NEBULA_RELAY_TARGET must be the other server's IPv4 address"
  for p in $PORTS; do
    # A port may name another exit than NEBULA_RELAY_TARGET: 443/tcp:203.0.113.9:8447.
    [[ $p =~ ^([0-9]{1,5})/(tcp|udp):(([0-9.]+):)?([0-9]{1,5})$ ]] \
      || die "relay port '$p' must look like 443/tcp:8447 or 443/tcp:203.0.113.9:8447"
    here=${BASH_REMATCH[1]} proto=${BASH_REMATCH[2]} to=${BASH_REMATCH[4]:-$TARGET} there=${BASH_REMATCH[5]}
    python3 -c 'import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])' "$to" 2>/dev/null \
      || die "relay port '$p' names '$to', not an IPv4 address"
    # Never the other server's SSH, agent, panel or certificate renewal.
    case $there in 22|80|8444|9443) die "relay port $there is not a VPN port; it is never forwarded" ;; esac
    [ "$here" != "$SSH_PORT" ] && [ "$here" != 80 ] || die "relay port $here is this server's own"
    flag=$([ "$proto" = tcp ] && echo -Hltn || echo -Hlun)
    [ -z "$(ss "$flag" "sport = :$here")" ] || die "relay port $here/$proto is already in use on this server"
    [ "$proto" = tcp ] && CHECK+="${CHECK:+,}$to:$there"
  done
  if [ -n "$REPORT_URL$REPORT_TOKEN" ]; then
    [[ $REPORT_URL =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?/v1/relays/[a-z0-9_-]+/up$ ]] \
      || die "NEBULA_RELAY_REPORT_URL must look like https://<control plane>/v1/relays/<code>/up"
    [[ $REPORT_TOKEN =~ ^[A-Za-z0-9_-]{16,}$ ]] \
      || die "NEBULA_RELAY_REPORT_TOKEN must be the control plane's token"
  fi
  [ -z "$CONNTRACK" ] || [[ $CONNTRACK =~ ^[0-9]+$ ]] || die "NEBULA_RELAY_CONNTRACK_MAX must be a number"
fi

# Checked: this is the relay now, kept for install.sh's next run.
if [ "$SRC" != "$ETC/relay.env" ]; then
  if [ -n "$PORTS" ]; then
    install -m 600 "$SRC" "$ETC/relay.env"
  else
    rm -f "$ETC/relay.env"
  fi
fi

# --- forwarding (ufw's before.rules, so it survives a reload) -------------
FILE=/etc/ufw/before.rules
# ufw reload leaves nat rules it no longer has; take the live ones out.
if command -v iptables > /dev/null; then
  iptables -t nat -S | grep -- '--comment nebula-relay' | sed 's/^-A /-D /' \
    | while read -r rule; do iptables -t nat $rule; done || true
fi
awk '/^# nebula-relay start/ { skip = 1 } !skip && !/--comment nebula-relay/ { print }
  /^# nebula-relay end/ { skip = 0 }' "$FILE" > "$FILE.nebula"
if [ -n "$PORTS" ]; then
  nat="# nebula-relay start: forwarded to $TARGET and any exit a port names\n*nat\n:PREROUTING ACCEPT [0:0]\n:POSTROUTING ACCEPT [0:0]\n"
  fwd=""
  for p in $PORTS; do
    here=${p%%/*}; proto=${p#*/}; proto=${proto%%:*}; there=${p##*:}
    rest=${p#*:}; to=$TARGET; [ "$rest" = "$there" ] || to=${rest%:*}
    nat+="-A PREROUTING -i $WAN -p $proto --dport $here -m comment --comment nebula-relay -j DNAT --to-destination $to:$there\n"
    nat+="-A POSTROUTING -o $WAN -d $to -p $proto --dport $there -m comment --comment nebula-relay -j MASQUERADE\n"
    # Only these ports, only to their exit, may be forwarded.
    fwd+="-A ufw-before-forward -i $WAN -o $WAN -d $to -p $proto --dport $there -m comment --comment nebula-relay -j ACCEPT\n"
  done
  nat+="COMMIT\n# nebula-relay end\n"
  awk -v nat="$nat" -v fwd="$fwd" '
    NR == 1 { printf "%s", nat }
    /^-A ufw-before-input -i lo -j ACCEPT/ && !done { printf "%s", fwd; done = 1 }
    { print }' "$FILE.nebula" > "$FILE.nebula2" && mv "$FILE.nebula2" "$FILE.nebula"
fi
cat "$FILE.nebula" > "$FILE" && rm -f "$FILE.nebula"

if [ -n "$PORTS" ]; then
  # Room to track every relayed connection; established ones idle out
  # after two hours instead of the kernel's five days.
  printf 'nf_conntrack\n' > /etc/modules-load.d/nebula-relay.conf; modprobe nf_conntrack
  printf 'net.netfilter.nf_conntrack_max=%s\nnet.netfilter.nf_conntrack_tcp_timeout_established=7200\n' \
    "${CONNTRACK:-131072}" > /etc/sysctl.d/99-nebula-relay.conf
  sysctl -q -p /etc/sysctl.d/99-nebula-relay.conf
  printf 'net.ipv4.ip_forward=1\n' > /etc/sysctl.d/99-nebula-forward.conf
  sysctl -q -p /etc/sysctl.d/99-nebula-forward.conf
else
  rm -f /etc/modules-load.d/nebula-relay.conf /etc/sysctl.d/99-nebula-relay.conf
fi
if command -v ufw > /dev/null && grep -q '^Status: active' <<<"$(ufw status)"; then
  # The installer's nat blocks would be added again beside the live ones.
  awk 'prev ~ /^# nebula-/ && /^\*nat/ { n = 1 } n && /^-A / { print } n && /^COMMIT/ { n = 0 } { prev = $0 }' "$FILE" \
    | sort -u | while read -r rule; do
      # shellcheck disable=SC2086 # the rule's words, as written in the file
      while iptables -t nat -D ${rule#-A } 2> /dev/null; do :; done
    done
  ufw reload > /dev/null
fi

# --- the agent checks the forwarded TCP ports answer from here -----------
if [ -f "$ETC/agent.env" ]; then
  before=$(grep '^NEBULA_RELAY_CHECK_TARGETS=' "$ETC/agent.env" || true)
  sed -i '/^NEBULA_RELAY_CHECK_TARGETS=/d' "$ETC/agent.env"
  [ -z "$CHECK" ] || printf 'NEBULA_RELAY_CHECK_TARGETS=%s\n' "$CHECK" >> "$ETC/agent.env"
  after=$(grep '^NEBULA_RELAY_CHECK_TARGETS=' "$ETC/agent.env" || true)
  # Not from inside a request the agent is answering: after it, with no wait.
  if [ "$before" != "$after" ] && systemctl is-active --quiet nebula-vpn-agent; then
    systemctl --no-block restart nebula-vpn-agent
  fi
fi

# --- and reports in itself, outward, every 30 seconds ---------------------
# TLS into Iran from abroad is filtered at times, and the control plane's own
# poll then fails while the relay works ("The relay reports in").
if [ -n "$PORTS" ] && [ -n "$REPORT_URL" ] && [ -n "$REPORT_TOKEN" ]; then
  install -m 600 /dev/null "$ETC/relay-report-token"
  printf '%s' "$REPORT_TOKEN" > "$ETC/relay-report-token"
  cat > /etc/systemd/system/nebula-relay-report.service <<UNIT
[Unit]
Description=Tell the exit's control plane this relay reaches it
[Service]
Type=oneshot
ExecStart=/bin/bash $(dirname "$(readlink -f "$0")")/relay-report.sh $REPORT_URL
UNIT
  cat > /etc/systemd/system/nebula-relay-report.timer <<'UNIT'
[Unit]
Description=Report the relay every 30 seconds
[Timer]
OnBootSec=30
OnUnitActiveSec=30
AccuracySec=5
[Install]
WantedBy=timers.target
UNIT
  systemctl daemon-reload; systemctl enable --now nebula-relay-report.timer > /dev/null 2>&1
else
  systemctl disable --now nebula-relay-report.timer > /dev/null 2>&1 || true
  rm -f /etc/systemd/system/nebula-relay-report.service /etc/systemd/system/nebula-relay-report.timer \
    "$ETC/relay-report-token"
fi
# --- and serves subscription links from inside Iran ----------------------
# A subscription made while this relay is up names this server: the iPhone
# apps fetching it reach a server in Iran, where the exit's own address and
# the CDN may not answer. Its own TLS site (:8445, install.sh) passes
# /v1/sub/ on to the control plane, outward the way the report goes.
SITE=/etc/nginx/conf.d/xray-8445.conf
# http-level half of the proxy: its masked log format. Named to load before
# xray-8445.conf, whose location uses it.
LOGCONF=/etc/nginx/conf.d/nebula-sub-log.conf
if [ -f "$SITE" ] && command -v nginx > /dev/null; then
  cp -a "$SITE" "$SITE.relay-bak"
  had_log=""; [ -f "$LOGCONF" ] && { had_log=1; cp -a "$LOGCONF" "$LOGCONF.relay-bak"; }
  rm -f "$LOGCONF"
  awk '/# nebula-sub-proxy start/ { skip = 1 } !skip { print } /# nebula-sub-proxy end/ { skip = 0 }' \
    "$SITE" > "$SITE.new" && cat "$SITE.new" > "$SITE" && rm -f "$SITE.new"
  if [ -n "$PORTS" ] && [ -n "$REPORT_URL" ]; then
    base=${REPORT_URL%%/v1/*}
    host=${base#https://}; host=${host%%:*}
    # One line per fetch, so a slow or failing link can be traced: never the
    # caller's address, and the link's secret replaced (it opens an account's
    # whole subscription). The tunnel paths stay unlogged (access_log off).
    cat > "$LOGCONF" <<'CONF'
# Written by relay-apply.sh: the relay's subscription proxy log, secret masked.
map $request_uri $nebula_sub_uri {
    ~^/v1/sub/[^/?]+ "/v1/sub/<redacted>";
    default          -;
}
log_format nebula_sub '$time_iso8601 "$request_method $nebula_sub_uri" $status $body_bytes_sent '
                      'rt=$request_time up=$upstream_addr ust=$upstream_status urt=$upstream_response_time';
CONF
    # IPv4 only: a relay without an IPv6 route would try the name's AAAA
    # addresses first, fail and log each time. A variable proxy_pass resolves
    # through `resolver`, which can leave IPv6 out; the system's nameservers.
    ns=$(awk '$1 == "nameserver" { a = $2; if (a ~ /:/) a = "[" a "]"; printf "%s ", a }' /etc/resolv.conf 2>/dev/null || true)
    proxy="    # nebula-sub-proxy start\n"
    proxy+="    location /v1/sub/ {\n"
    if [ -n "$ns" ]; then
      proxy+="        resolver ${ns}valid=300s ipv6=off;\n"
      proxy+="        resolver_timeout 5s;\n"
      proxy+="        set \$nebula_sub_upstream $base;\n"
      proxy+="        proxy_pass \$nebula_sub_upstream;\n"
    else
      proxy+="        proxy_pass $base;\n"
    fi
    proxy+="        proxy_ssl_server_name on;\n"
    proxy+="        proxy_ssl_name $host;\n"
    proxy+="        proxy_set_header Host $host;\n"
    proxy+="        proxy_set_header X-Forwarded-For \$remote_addr;\n"
    proxy+="        proxy_read_timeout 60s;\n"
    proxy+="        limit_req zone=nebula_api burst=20 nodelay;\n"
    proxy+="        access_log /var/log/nginx/nebula-sub.log nebula_sub;\n"
    # nginx's error lines quote the request line, secret included.
    proxy+="        error_log /var/log/nginx/error.log alert;\n"
    proxy+="    }\n"
    proxy+="    # nebula-sub-proxy end\n"
    awk -v block="$proxy" '/^ *location \/v1\/ \{/ && !done { printf "%s", block; done = 1 } { print }' \
      "$SITE" > "$SITE.new" && cat "$SITE.new" > "$SITE" && rm -f "$SITE.new"
  fi
  if nginx -t > /dev/null 2>&1; then
    systemctl reload nginx
    rm -f "$SITE.relay-bak" "$LOGCONF.relay-bak"
  else
    mv "$SITE.relay-bak" "$SITE"
    rm -f "$LOGCONF"; [ -z "$had_log" ] || mv "$LOGCONF.relay-bak" "$LOGCONF"
    echo "relay: nginx refused the subscription proxy; left as it was" >&2
  fi
fi

echo "relay: ${PORTS:-none}"
