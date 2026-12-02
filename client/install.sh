#!/bin/bash
# Office AI-proxy automation for macOS and Linux (Windows: install.ps1).
#
# Installs:
#   - gost: local proxy on 127.0.0.1:1080 (HTTP + SOCKS5), always running.
#     On the office network, hosts from the office PAC go through the office
#     proxy and everything else is direct. Elsewhere, everything is direct
#     and the office proxy is never contacted.
#   - proxy-relay (macOS only): a loopback TCP relay, 127.0.0.1:18080 ->
#     the office proxy, run by Apple's signed /usr/bin/python3 under
#     launchd. Endpoint security (e.g. ESET) blocks unsigned processes that
#     launchd starts -- gost included -- from reaching LAN addresses ("no
#     route to host"), but allows Apple-signed binaries; so gost dials the
#     relay on loopback and the relay performs the office hop. Skipped when
#     the system python3 (Command Line Tools) is missing, in which case
#     gost dials the office proxy directly as before.
#   - proxy-auto: watcher that switches gost between those two modes
#     (refreshing its host list from the PAC). If present, it also sets the
#     proxy env in ~/.claude/settings.json and, on macOS, switches the
#     "office local" network location.
#     macOS: launchd agent, runs on every network change.
#     Linux: systemd user service, checks every 15s.
#   - System proxy: points the OS proxy settings (what browsers use) at gost,
#     so browser traffic is split too. macOS: every network service in every
#     location (asks for your password once). Linux: GNOME, if present.
#     Uninstall turns it off again wherever it still points at gost.
#
# Served by the proxy container's nginx, which fills in PAC_URL. Usage:
#   curl -fsSL http://<server>:<pac port>/install.sh | bash                install or update
#   curl -fsSL http://<server>:<pac port>/install.sh | bash -s uninstall   remove everything
# Running a local copy needs PAC_URL set:
#   PAC_URL=http://<server>:<pac port>/proxy.pac bash client/install.sh
#
# The proxy host/port and host list come from the PAC. Overrides (env vars):
#   PROXY_HOST, PROXY_PORT, OFFICE_NET (IP prefix that counts as "office";
#   default: first three octets of PROXY_HOST), LISTEN, RELAY (macOS
#   loopback relay address, default 127.0.0.1:18080), GOST_VERSION,
#   SYSTEM_PROXY=0 (leave the OS proxy settings alone)

# Braces make bash read the whole script before running any of it, so
# commands that read stdin can't swallow the rest of a piped script.
{
set -eu

PAC_URL=${PAC_URL:-__PAC_URL__}
LISTEN=${LISTEN:-127.0.0.1:1080}
RELAY=${RELAY:-127.0.0.1:18080}   # macOS loopback relay for the office hop
LOC_ON=${LOC_ON:-office local}
LOC_OFF=${LOC_OFF:-Automatic}
GOST_VERSION=${GOST_VERSION:-3.3.1}           # used when downloading gost
SYSTEM_PROXY=${SYSTEM_PROXY:-1}
# Kept off the system proxy: loopback, link-local and private networks
# (which includes the office proxy and PAC server).
BYPASS=(localhost 127.0.0.1 ::1 '*.local' 169.254.0.0/16 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16)

OS=$(uname -s)
BIN=$HOME/.local/bin
CONF=$HOME/.config/proxy-auto
case $OS in
  Darwin)
    LOGS=$HOME/Library/Logs
    AGENTS=$HOME/Library/LaunchAgents
    DOMAIN=gui/$(id -u)
    AUTO_LABEL=ai.aidol.proxy-auto
    GOST_LABEL=ai.aidol.gost
    RELAY_LABEL=ai.aidol.proxy-relay ;;
  Linux)
    LOGS=${XDG_STATE_HOME:-$HOME/.local/state}/proxy-auto
    UNITS=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user ;;
  *) echo "Unsupported OS: $OS (use install.ps1 on Windows)" >&2; exit 1 ;;
esac

say() { printf '==> %s\n' "$*"; }
die() { printf '%s\n' "$*" >&2; exit 1; }

uninstall() {
  if [ -f "$CONF/config" ]; then
    LISTEN=$(. "$CONF/config"; echo "${LISTEN:-$LISTEN}")
  fi
  # System proxy off before gost goes away, so browsing never points at a
  # dead proxy (and on macOS after proxy-auto stops, so it can't switch
  # locations underneath us).
  if [ "$OS" = Darwin ]; then
    launchctl bootout "$DOMAIN/$AUTO_LABEL" 2>/dev/null || true
    system_proxy off
    launchctl bootout "$DOMAIN/$GOST_LABEL" 2>/dev/null || true
    launchctl bootout "$DOMAIN/$RELAY_LABEL" 2>/dev/null || true
    rm -f "$AGENTS/$AUTO_LABEL.plist" "$AGENTS/$GOST_LABEL.plist" \
          "$AGENTS/$RELAY_LABEL.plist"
  else
    system_proxy off
    systemctl --user disable --now proxy-auto.service proxy-auto-gost.service 2>/dev/null || true
    rm -f "$UNITS/proxy-auto.service" "$UNITS/proxy-auto-gost.service"
    systemctl --user daemon-reload 2>/dev/null || true
  fi
  rm -f "$BIN/proxy-auto"
  rm -rf "$CONF"
  say "Removed proxy-auto. gost itself was left installed."
}

is_gost3() { [ -x "$1" ] && "$1" -V 2>/dev/null | grep -q '^gost 3'; }

# Sets GOST to a gost v3 binary: existing one, Homebrew, or a release download.
install_gost() {
  local g arch os url tmp
  for g in "$BIN/gost" "$(command -v gost || true)"; do
    if [ -n "$g" ] && is_gost3 "$g"; then GOST=$g; return; fi
  done
  if [ "$OS" = Darwin ] && command -v brew >/dev/null; then
    say "Installing gost (Homebrew)"
    brew install gost
    GOST=$(brew --prefix)/bin/gost
    return
  fi
  case $(uname -m) in
    x86_64|amd64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) die "No gost build for $(uname -m); install gost v3 manually and re-run." ;;
  esac
  os=$(echo "$OS" | tr '[:upper:]' '[:lower:]')
  url=https://github.com/go-gost/gost/releases/download/v$GOST_VERSION/gost_${GOST_VERSION}_${os}_${arch}.tar.gz
  say "Downloading gost $GOST_VERSION"
  tmp=$(mktemp -d)
  curl -fsSL "$url" | tar -xz -C "$tmp" gost || { rm -rf "$tmp"; die "Download failed: $url"; }
  install -m 755 "$tmp/gost" "$BIN/gost"
  rm -rf "$tmp"
  GOST=$BIN/gost
}

# macOS proxy settings are per network service *and* per location, and
# networksetup only edits the current location, so visit each one.
mac_locations() { scselect 2>/dev/null | awk -F'[()]' '/^ /{print $2}'; }
mac_current_location() { scselect 2>/dev/null | awk -F'[()]' '/^ \*/{print $2}'; }
mac_services() { networksetup -listallnetworkservices | tail -n +2 | grep -v '^\*'; }

# "host:port" a networksetup -get*proxy command reports, if enabled.
mac_proxy_of() {
  networksetup "$1" "$2" | awk '/^Enabled:/{e=$2} /^Server:/{s=$2} /^Port:/{p=$2}
    END{if (e == "Yes") print s ":" p}'
}

mac_system_proxy() {  # $1 = on|off
  local host=${LISTEN%:*} port=${LISTEN##*:} start loc svc
  if [ "$1" = on ]; then
    say "Pointing the system proxy at gost (needs your password)"
  fi
  sudo -v || { say "No sudo: skipped the system proxy. Set HTTP/HTTPS proxy to $LISTEN manually."; return 0; }
  start=$(mac_current_location)
  mac_locations | while IFS= read -r loc; do
    if [ "$loc" != "$(mac_current_location)" ]; then
      scselect "$loc" >/dev/null && sleep 1
    fi
    mac_services | while IFS= read -r svc; do
      if [ "$1" = on ]; then
        sudo networksetup -setwebproxy "$svc" "$host" "$port" &&
        sudo networksetup -setsecurewebproxy "$svc" "$host" "$port" &&
        sudo networksetup -setproxybypassdomains "$svc" "${BYPASS[@]}" ||
          say "  could not set proxy on $loc / $svc"
      else
        if [ "$(mac_proxy_of -getwebproxy "$svc")" = "$LISTEN" ]; then
          sudo networksetup -setwebproxystate "$svc" off || true
        fi
        if [ "$(mac_proxy_of -getsecurewebproxy "$svc")" = "$LISTEN" ]; then
          sudo networksetup -setsecurewebproxystate "$svc" off || true
        fi
      fi
    done
  done
  if [ -n "$start" ] && [ "$start" != "$(mac_current_location)" ]; then
    scselect "$start" >/dev/null
  fi
}

gnome_system_proxy() {  # $1 = on|off
  local host=${LISTEN%:*} port=${LISTEN##*:} ignore b
  if ! command -v gsettings >/dev/null ||
     ! gsettings list-schemas 2>/dev/null | grep -qx org.gnome.system.proxy; then
    [ "$1" = on ] && say "No GNOME proxy settings found: point your browser/desktop proxy at http://$LISTEN manually."
    return 0
  fi
  if [ "$1" = on ]; then
    say "Pointing the GNOME system proxy at gost"
    ignore=
    for b in "${BYPASS[@]}"; do ignore="$ignore${ignore:+, }'$b'"; done
    gsettings set org.gnome.system.proxy.http host "$host"
    gsettings set org.gnome.system.proxy.http port "$port"
    gsettings set org.gnome.system.proxy.https host "$host"
    gsettings set org.gnome.system.proxy.https port "$port"
    gsettings set org.gnome.system.proxy ignore-hosts "[$ignore]"
    gsettings set org.gnome.system.proxy mode manual
  elif [ "$(gsettings get org.gnome.system.proxy mode)" = "'manual'" ] &&
       [ "$(gsettings get org.gnome.system.proxy.http host)" = "'$host'" ] &&
       [ "$(gsettings get org.gnome.system.proxy.http port)" = "$port" ]; then
    gsettings set org.gnome.system.proxy mode none
  fi
}

system_proxy() {  # $1 = on|off
  [ "$SYSTEM_PROXY" = 1 ] || return 0
  if [ "$OS" = Darwin ]; then
    mac_system_proxy "$1"
  else
    gnome_system_proxy "$1" || true
  fi
}

if [ "${1:-}" = uninstall ]; then
  uninstall
  exit 0
fi

command -v curl >/dev/null || die "curl is required"
case $PAC_URL in
  http://*|https://*) ;;
  *) die "Set PAC_URL, e.g. PAC_URL=http://192.168.50.200:44081/proxy.pac bash install.sh" ;;
esac
PAC=$(curl -fsS -m 10 --noproxy '*' "$PAC_URL") ||
  die "Can't fetch $PAC_URL. Run this on the office network."
# PAC line: var PROXY = "PROXY host:port";
# PAC_PROXY is what the office PAC names; proxy-auto checks for it to tell
# the real office network from a lookalike.
PAC_PROXY=$(printf '%s\n' "$PAC" | sed -n 's/.*"PROXY \([^:"]*:[0-9]*\)".*/\1/p' | head -1)
[ -n "$PAC_PROXY" ] || die "Couldn't find 'PROXY host:port' in $PAC_URL"
PROXY_HOST=${PROXY_HOST:-${PAC_PROXY%:*}}
PROXY_PORT=${PROXY_PORT:-${PAC_PROXY##*:}}
OFFICE_NET=${OFFICE_NET:-${PROXY_HOST%.*}.}
say "Office proxy: $PROXY_HOST:$PROXY_PORT (office network: $OFFICE_NET*)"

if [ "$OS" = Linux ]; then
  command -v ip >/dev/null || die "iproute2 ('ip' command) is required"
  # Shells without a login session (some SSH/sudo setups) lack this.
  if [ -z "${XDG_RUNTIME_DIR:-}" ] && [ -d "/run/user/$(id -u)" ]; then
    export XDG_RUNTIME_DIR=/run/user/$(id -u)
  fi
  systemctl --user show-environment >/dev/null 2>&1 ||
    die "A systemd user session is required (systemctl --user). On a headless machine, run
  sudo loginctl enable-linger $USER
then log in again and re-run this script."
fi

mkdir -p "$BIN" "$CONF" "$LOGS"
install_gost
if ! command -v jq >/dev/null; then
  if [ "$OS" = Darwin ] && command -v brew >/dev/null; then
    brew install jq
  else
    say "jq not found: Claude Code settings won't be updated (install jq and re-run to enable)"
  fi
fi

say "Writing config to $CONF"
cat > "$CONF/config" <<EOF
PROXY_HOST="$PROXY_HOST"
PROXY_PORT="$PROXY_PORT"
PAC_PROXY="$PAC_PROXY"
PAC_URL="$PAC_URL"
OFFICE_NET="$OFFICE_NET"
LOC_ON="$LOC_ON"
LOC_OFF="$LOC_OFF"
LOG="$LOGS/proxy-auto.log"
LISTEN="$LISTEN"
EOF

# macOS: gost's office hop runs through a loopback relay (see the header)
# when Apple's system python3 is present; otherwise it dials the office
# proxy directly, which endpoint security may block.
USE_RELAY=0
if [ "$OS" = Darwin ]; then
  if [ -x /Library/Developer/CommandLineTools/usr/bin/python3 ]; then
    USE_RELAY=1
  else
    say "No system python3 (xcode-select --install): the office proxy will be dialed directly"
  fi
fi

# gost runs gost.yaml, which proxy-auto keeps as a copy of one of these.
OFFICE_DIAL=$PROXY_HOST:$PROXY_PORT
HOP_DESC="directly to $PROXY_HOST:$PROXY_PORT"
if [ "$USE_RELAY" = 1 ]; then
  OFFICE_DIAL=$RELAY
  HOP_DESC="via the loopback relay at $RELAY, run by Apple's signed
# python3 (agent $RELAY_LABEL): endpoint security such as ESET blocks
# unsigned launchd processes like gost from dialing LAN addresses"
  say "Writing the office-proxy relay to $CONF/relay.py"
  cat > "$CONF/relay.py" <<'RELAY_PY'
#!/usr/bin/python3
# Loopback relay to the office proxy, run by launchd (proxy-relay agent).
# gost's office chain dials this on loopback instead of the office proxy
# directly: endpoint security (e.g. ESET) blocks unsigned processes that
# launchd starts -- gost included -- from reaching LAN addresses, but
# allows Apple-signed binaries, and /usr/bin/python3 is signed by Apple.
# Usage: relay.py listen_addr target_addr   (host:port, both required)
import socket
import sys
import threading


def pipe(src, dst):
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
        for sock in (src, dst):
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


def handle(client, target):
    try:
        upstream = socket.create_connection(target, timeout=10)
    except OSError:
        client.close()
        return
    upstream.settimeout(None)  # the timeout is for connecting only; replies may pause
    threading.Thread(target=pipe, args=(client, upstream), daemon=True).start()
    pipe(upstream, client)


if len(sys.argv) != 3:
    sys.exit("usage: relay.py listen_addr target_addr")
listen = sys.argv[1].rpartition(":")
target = sys.argv[2].rpartition(":")
listen = (listen[0], int(listen[2]))
target = (target[0], int(target[2]))

server = socket.socket()
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
server.bind(listen)
server.listen(128)
print("relay %s:%d -> %s:%d" % (listen + target), file=sys.stderr)
while True:
    client, _ = server.accept()
    threading.Thread(target=handle, args=(client, target), daemon=True).start()
RELAY_PY
else
  rm -f "$CONF/relay.py"
fi

cat > "$CONF/gost-office.yaml" <<EOF
# Generated by proxy-auto install.sh. Office mode: hosts in hosts.txt go
# through the office proxy; everything else connects directly.
# Office hop: $HOP_DESC.
services:
- name: local
  addr: $LISTEN
  handler: { type: auto, chain: office }
  listener: { type: tcp }
chains:
- name: office
  hops:
  - name: hop-0
    bypass: office-hosts
    nodes:
    - name: office-proxy
      addr: $OFFICE_DIAL
      connector: { type: http }
      dialer: { type: tcp }
bypasses:
- name: office-hosts
  whitelist: true
  reload: 60s
  file:
    path: $CONF/hosts.txt
# Per-connection lines are info level and grew this log by GBs a day.
log: { level: warn }
EOF

cat > "$CONF/gost-direct.yaml" <<EOF
# Generated by proxy-auto install.sh. Direct mode (off the office network):
# everything connects directly.
services:
- name: local
  addr: $LISTEN
  handler: { type: auto }
  listener: { type: tcp }
log: { level: warn }
EOF
# Start direct; proxy-auto switches to office mode if we're there.
cp "$CONF/gost-direct.yaml" "$CONF/gost.yaml"
rm -f "$CONF/ai.aidol.gost.plist"   # from older macOS versions

say "Installing $BIN/proxy-auto"
cat > "$BIN/proxy-auto" <<'SCRIPT'
#!/bin/bash
# Toggle the office AI proxy setup (macOS + Linux). Installed by
# proxy-auto install.sh.
# On (office) when this machine's IP starts with $OFFICE_NET, the PAC at
# $PAC_URL names $PAC_PROXY, AND the proxy port is reachable:
#   - gost: switch between office mode (PAC hosts via the office proxy) and
#     direct mode; refresh its hosts from the PAC
#   - Claude Code: add/remove proxy env in ~/.claude/settings.json (if present)
#   - macOS: switch network location to $LOC_ON (only if it exists)
#
#   proxy-auto                 check once (macOS launchd runs this on network change)
#   proxy-auto watch           check every 15s (Linux systemd service)
#   proxy-auto refresh-hosts   re-sync the host list from the PAC

CONF=$HOME/.config/proxy-auto
. "$CONF/config"
HOSTS=$CONF/hosts.txt
SETTINGS=$HOME/.claude/settings.json
OS=$(uname -s)
PATH=/usr/sbin:/usr/bin:/bin:/sbin:/opt/homebrew/bin:/usr/local/bin:$PATH

log() { printf '%s %s\n' "$(date '+%F %T')" "$*" >> "$LOG"; }

# PAC HOST_PATTERNS_STR -> one gost matcher per line ("*.x" -> ".x", which
# gost treats as x and all its subdomains, same as the PAC).
refresh_hosts() {
  local tmp
  tmp=$(mktemp "$HOSTS.XXXXXX") || return 1
  curl -fsS -m 5 --noproxy '*' "$PAC_URL" 2>/dev/null |
    sed -n 's/.*HOST_PATTERNS_STR *= *"\([^"]*\)".*/\1/p' |
    tr ',' '\n' |
    sed 's/^[[:space:]]*//; s/[[:space:]]*$//; s/^\*\./\./' |
    grep -v '^$' | sort -u > "$tmp"
  if [ ! -s "$tmp" ]; then
    rm -f "$tmp"; log "hosts: could not read $PAC_URL, keeping current list"; return 1
  fi
  if cmp -s "$tmp" "$HOSTS"; then
    rm -f "$tmp"; touch "$HOSTS"
  else
    mv "$tmp" "$HOSTS" && log "hosts: updated from PAC ($(wc -l < "$HOSTS" | tr -d ' ') entries)"
  fi
}

local_ip() {
  if [ "$OS" = Darwin ]; then
    local ifc
    ifc=$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')
    [ -n "$ifc" ] && ipconfig getifaddr "$ifc" 2>/dev/null
  else
    ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p'
  fi
}

# Only the office PAC server serves a PAC naming our proxy; a lookalike
# network on the same subnet (e.g. a home router) won't. A few tries, since
# this can run while a new network is still coming up.
office_pac() {
  local i
  for i in 1 2 3; do
    curl -fsS -m 3 --noproxy '*' "$PAC_URL" 2>/dev/null |
      grep -qF "\"PROXY $PAC_PROXY\"" && return 0
    [ $i = 3 ] || sleep 1
  done
  return 1
}

reachable() {
  if [ "$OS" = Darwin ]; then
    nc -z -G 1 "$PROXY_HOST" "$PROXY_PORT" 2>/dev/null
  else
    timeout 2 bash -c "exec 3<>/dev/tcp/$PROXY_HOST/$PROXY_PORT" 2>/dev/null
  fi
}

# MAC of the default gateway, to tell the office router from a lookalike
# network on the same subnet without needing anything beyond the LAN.
gateway_mac() {
  local gw mac
  if [ "$OS" = Darwin ]; then
    gw=$(route -n get default 2>/dev/null | awk '/gateway:/{print $2}')
    [ -n "$gw" ] || return 1
    mac=$(arp -n "$gw" 2>/dev/null | awk '/ at /{print $4; exit}')
    case $mac in *:*) ;; *)
      ping -c 1 -t 1 "$gw" >/dev/null 2>&1
      mac=$(arp -n "$gw" 2>/dev/null | awk '/ at /{print $4; exit}') ;;
    esac
  else
    gw=$(ip -4 route show default 2>/dev/null | awk '{print $3; exit}')
    [ -n "$gw" ] || return 1
    mac=$(ip neigh show "$gw" 2>/dev/null | awk '/lladdr/{print $5; exit}')
    case $mac in *:*) ;; *)
      ping -c 1 -W 1 "$gw" >/dev/null 2>&1
      mac=$(ip neigh show "$gw" 2>/dev/null | awk '/lladdr/{print $5; exit}') ;;
    esac
  fi
  case $mac in *:*) echo "$mac" ;; *) return 1 ;; esac
}

OFFICE_GW=$CONF/office-gateway   # gateway MAC at the last good office check
CHECK_FAILING=$CONF/office-check-failing

# 0 = on, 1 = off, 2 = leave things alone: no IP yet (a location switch
# briefly drops the address), or the office check failed while we're still
# behind the office gateway -- the network is half up (wake from sleep,
# Wi-Fi roaming), and flipping to direct would just restart gost twice.
proxy_wanted() {
  local ip i gw
  for i in 1 2 3 4 5 6 7 8 9 10; do
    ip=$(local_ip)
    [ -n "$ip" ] && break
    sleep 1
  done
  [ -z "$ip" ] && return 2
  case $ip in "$OFFICE_NET"*) ;; *) rm -f "$CHECK_FAILING"; return 1 ;; esac
  gw=$(gateway_mac)
  if office_pac && reachable; then
    [ -n "$gw" ] && echo "$gw" > "$OFFICE_GW"
    if [ -f "$CHECK_FAILING" ]; then rm -f "$CHECK_FAILING"; log "office check: ok again"; fi
    return 0
  fi
  # No gateway MAC at all means the link is up but not passing traffic yet
  # (USB Ethernet adapters after wake); a lookalike network would answer.
  # Switching to direct here would also leave a manual-IP office location
  # for DHCP, which is exactly what fails on such a link.
  if [ -z "$gw" ] || { [ -f "$OFFICE_GW" ] && [ "$gw" = "$(cat "$OFFICE_GW")" ]; }; then
    if [ ! -f "$CHECK_FAILING" ]; then
      if [ -n "$gw" ]; then
        log "office check: failed behind the office gateway; keeping current mode"
      else
        log "office check: failed with the gateway not answering; keeping current mode"
      fi
    fi
    touch "$CHECK_FAILING"
    return 2
  fi
  rm -f "$CHECK_FAILING"
  return 1
}

# Power Nap / maintenance wakes ("DarkWake") bring the network only partly
# up and fire our network-change trigger every ~15 min while asleep. Nobody
# is using the proxy then; judge the network on a real wake instead.
dark_wake() {
  [ "$OS" = Darwin ] || return 1
  local caps
  caps=$(pmset -g systemstate 2>/dev/null) || return 1
  case $caps in *"Capabilities are:"*) ;; *) return 1 ;; esac
  case $caps in *Graphics*) return 1 ;; *) return 0 ;; esac
}

# Switching location changes SystemConfiguration, which re-runs us (launchd
# WatchPaths). If the new location itself breaks the office check (e.g. two
# interfaces on the office subnet), we'd switch back, get re-run, switch
# again... forever. LAST_SWITCH ("<epoch> <location>") records our last
# switch; HOLD (an epoch) pauses location switching until then.
LAST_SWITCH=$CONF/location-last-switch
HOLD=$CONF/location-hold
SETTLE=20        # s after our own switch before judging the new location
FLAP_WINDOW=120  # undoing a switch to $LOC_ON within this many s = flapping
HOLD_FOR=3600    # s to stay on $LOC_OFF after flapping

# Give a location we just switched to time to come up before checking it.
settle() {
  [ "$OS" = Darwin ] && [ -f "$LAST_SWITCH" ] || return 0
  local t wait
  read -r t _ < "$LAST_SWITCH"
  wait=$(( t + SETTLE - $(date +%s) ))
  [ "$wait" -gt 0 ] && [ "$wait" -le "$SETTLE" ] && sleep "$wait"
  return 0
}

set_system() {  # $1 = on|off (macOS only)
  [ "$OS" = Darwin ] || return 0
  scselect 2>/dev/null | grep -qF "($LOC_ON)" || return 0
  local want cur now t to until
  now=$(date +%s)
  if [ -f "$HOLD" ]; then
    read -r until < "$HOLD"
    if [ "${until:-0}" -gt "$now" ]; then want=$LOC_OFF; else rm -f "$HOLD"; fi
  fi
  if [ -z "$want" ]; then
    if [ "$1" = on ]; then want=$LOC_ON; else want=$LOC_OFF; fi
  fi
  cur=$(scselect 2>/dev/null | awk -F'[()]' '/^ \*/{print $2}')
  [ "$cur" = "$want" ] && return 0
  if [ "$want" = "$LOC_OFF" ] && [ "$cur" = "$LOC_ON" ] && [ -f "$LAST_SWITCH" ]; then
    read -r t to < "$LAST_SWITCH"
    if [ "$to" = "$LOC_ON" ] && [ $(( now - t )) -lt "$FLAP_WINDOW" ]; then
      echo $(( now + HOLD_FOR )) > "$HOLD"
      log "system: $LOC_ON breaks the office check; staying on $LOC_OFF for $(( HOLD_FOR / 60 ))m (rm $HOLD to retry sooner)"
    fi
  fi
  if scselect "$want" >/dev/null 2>&1; then
    echo "$now $want" > "$LAST_SWITCH"
    log "system: location $cur -> $want"
  else
    log "system: FAILED to switch location to $want"
  fi
}

set_claude() {  # $1 = on|off
  [ -f "$SETTINGS" ] && command -v jq >/dev/null || return 0
  local p="http://$LISTEN" filter tmp   # via gost: only PAC hosts take the slower office hop
  if [ "$1" = on ]; then
    filter='.env = ((.env // {}) + {HTTP_PROXY: $p, HTTPS_PROXY: $p, NO_PROXY: "localhost,127.0.0.1,::1,.local,.aitention.com,.numa"})'
  else
    filter='del(.env.HTTP_PROXY, .env.HTTPS_PROXY, .env.NO_PROXY) | if .env == {} then del(.env) else . end'
  fi
  tmp=$(mktemp "$SETTINGS.XXXXXX") || return 1
  if jq --indent 2 --arg p "$p" "$filter" "$SETTINGS" > "$tmp" && jq empty "$tmp" 2>/dev/null; then
    if cmp -s "$tmp" "$SETTINGS"; then
      rm -f "$tmp"
    else
      mv "$tmp" "$SETTINGS" && log "claude settings: proxy $1"
    fi
  else
    rm -f "$tmp"; log "claude settings: FAILED to set proxy $1"
  fi
}

gost_restart() {
  if [ "$OS" = Darwin ]; then
    # Not loaded (e.g. mid-install): it reads gost.yaml when it starts.
    launchctl print "gui/$(id -u)/ai.aidol.gost" >/dev/null 2>&1 || return 0
    launchctl kickstart -k "gui/$(id -u)/ai.aidol.gost"
  else
    systemctl --user restart proxy-auto-gost.service
  fi
}

# gost always runs so 127.0.0.1:1080 keeps working everywhere; only its
# config changes. It's restarted only when the mode actually changes.
set_gost() {  # $1 = on|off
  local mode=direct
  if [ "$1" = on ]; then
    mode=office
    # Re-sync hosts on entering the office and at least hourly while there.
    if ! cmp -s "$CONF/gost-office.yaml" "$CONF/gost.yaml" ||
       [ -z "$(find "$HOSTS" -mmin -60 2>/dev/null)" ]; then
      refresh_hosts
    fi
  fi
  cmp -s "$CONF/gost-$mode.yaml" "$CONF/gost.yaml" && return 0
  cp "$CONF/gost-$mode.yaml" "$CONF/gost.yaml"
  if gost_restart >/dev/null 2>&1; then
    log "gost: $mode mode"
  else
    log "gost: FAILED to restart in $mode mode"
  fi
}

check() {
  local state
  dark_wake && return 0
  settle
  proxy_wanted
  case $? in
    0) state=on ;;
    1) state=off ;;
    *) return 0 ;;
  esac
  set_system $state
  set_claude $state
  set_gost $state
}

case ${1:-check} in
  refresh-hosts) refresh_hosts ;;
  watch) while :; do check; sleep 15; done ;;
  *) check ;;
esac
SCRIPT
chmod +x "$BIN/proxy-auto"

say "Fetching host list from $PAC_URL"
"$BIN/proxy-auto" refresh-hosts || die "No host list found in $PAC_URL"

say "Installing background services"
if [ "$OS" = Darwin ]; then
  mkdir -p "$AGENTS"
  cat > "$AGENTS/$GOST_LABEL.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$GOST_LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$GOST</string>
    <string>-C</string>
    <string>$CONF/gost.yaml</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardErrorPath</key>
  <string>$LOGS/gost.log</string>
</dict>
</plist>
EOF
  cat > "$AGENTS/$AUTO_LABEL.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$AUTO_LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$BIN/proxy-auto</string>
  </array>
  <key>WatchPaths</key>
  <array>
    <string>/Library/Preferences/SystemConfiguration</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <!-- Also re-check every 5 min, in case a check failed mid network change. -->
  <key>StartInterval</key>
  <integer>300</integer>
  <key>ThrottleInterval</key>
  <integer>5</integer>
</dict>
</plist>
EOF
  # Restart all so an update picks up new config. Pick the mode while gost
  # is stopped, so it starts once in the right mode (launchd delays a quick
  # second restart by ~10s).
  launchctl bootout "$DOMAIN/$GOST_LABEL" 2>/dev/null || true
  : > "$LOGS/gost.log"   # drop logs from older installs that logged every connection
  launchctl bootout "$DOMAIN/$AUTO_LABEL" 2>/dev/null || true
  launchctl bootout "$DOMAIN/$RELAY_LABEL" 2>/dev/null || true
  if [ "$USE_RELAY" = 1 ]; then
    cat > "$AGENTS/$RELAY_LABEL.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$RELAY_LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/python3</string>
    <string>$CONF/relay.py</string>
    <string>$RELAY</string>
    <string>$PROXY_HOST:$PROXY_PORT</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardErrorPath</key>
  <string>$LOGS/proxy-relay.log</string>
</dict>
</plist>
EOF
  else
    rm -f "$AGENTS/$RELAY_LABEL.plist"
  fi
  # While proxy-auto is stopped, so it can't switch locations underneath us.
  system_proxy on
  "$BIN/proxy-auto" || true
  # Relay before gost: in office mode gost dials it on loopback.
  if [ "$USE_RELAY" = 1 ]; then
    launchctl bootstrap "$DOMAIN" "$AGENTS/$RELAY_LABEL.plist"
  fi
  launchctl bootstrap "$DOMAIN" "$AGENTS/$GOST_LABEL.plist"
  launchctl bootstrap "$DOMAIN" "$AGENTS/$AUTO_LABEL.plist"
  LOG_HINT="$LOGS/proxy-auto.log, $LOGS/gost.log"
  if [ "$USE_RELAY" = 1 ]; then
    LOG_HINT="$LOG_HINT, $LOGS/proxy-relay.log"
  fi
else
  mkdir -p "$UNITS"
  cat > "$UNITS/proxy-auto-gost.service" <<EOF
[Unit]
Description=gost local proxy (mode switched by proxy-auto)

[Service]
ExecStart=$GOST -C $CONF/gost.yaml
Restart=always
RestartSec=2

[Install]
WantedBy=default.target
EOF
  cat > "$UNITS/proxy-auto.service" <<EOF
[Unit]
Description=Switch gost between office and direct mode

[Service]
ExecStart=$BIN/proxy-auto watch
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
EOF
  systemctl --user daemon-reload
  systemctl --user enable proxy-auto-gost.service proxy-auto.service >/dev/null 2>&1
  systemctl --user restart proxy-auto-gost.service
  systemctl --user restart proxy-auto.service
  system_proxy on
  LOG_HINT="$LOGS/proxy-auto.log, journalctl --user -u proxy-auto-gost"
fi

sleep 3
if cmp -s "$CONF/gost-office.yaml" "$CONF/gost.yaml"; then
  say "Done. gost is running on $LISTEN in office mode (PAC hosts via $PROXY_HOST:$PROXY_PORT)."
else
  say "Done. gost is running on $LISTEN in direct mode (not on the office network)."
fi
echo "    Apps that ignore the system proxy: use http://$LISTEN or socks5h://$LISTEN."
echo "    Logs: $LOG_HINT"
exit 0
}
