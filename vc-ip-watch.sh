#!/bin/bash
# Self-healing: restart the Virtual Connector stack as soon as the IP of the network interface
# changes (DHCP change). The renderer/master-process bind their UPnP/SSDP to the IP that was valid
# at start-up; if it changes they are bound to a dead address -> SSDP/subscribe errors and the
# device disappears from the app/HA/MA. This watcher then restarts vc-connector, which binds to the
# current IP again. With a FIXED IP nothing changes, so it never restarts anything.
# It also keeps /tmp/vc-master.log small (a host logs ~1 GB a day; on a Pi /tmp is RAM), and on a
# host it restarts Teufel's meta-server and web-service at night once they grew too big (both leak).
# If vc-connector still fails (OOM kill), it is started again.
set -u
FIXED_IFACE=${IFACE:-}       # follow the default route unless IFACE is given (cable <-> WiFi changes count too)
last=""
# during a setup with the Raumfeld app the WiFi is the "Raumfeld Setup" access point (192.168.0.1):
# that is not a network change — restarting then would end the setup
setup_ap(){ nmcli -t -f NAME con show --active 2>/dev/null | grep -qx "vc-setup-ap"; }
TOOLS=${TOOLS:-/opt/virtualtools}
. "$TOOLS/vc-device.sh" 2>/dev/null || { ROOT=${ROOT:-/opt/rfconnector}; HWID=9; }   # ROOT, HWID (Connector or Expand)
MLOG=/tmp/vc-master.log
LOGMAX=$(( ${VC_LOG_MAX_MB:-20} * 1024 * 1024 ))
# the firmware writes with O_APPEND, so truncating in place is safe; the last half is kept in .1
cap_log(){ local s; s=$(stat -c %s "$MLOG" 2>/dev/null) || return 0; [ "$s" -gt "$LOGMAX" ] || return 0
  tail -c $(( LOGMAX / 2 )) "$MLOG" > "$MLOG.1"; : > "$MLOG"; }
# Two of Teufel's host processes leak memory, also when idle: meta-server (the library, ~45 MB a
# day) and web-service (~150 MB a day: every session-less /ping, e.g. from Music Assistant every
# 3.5 s, creates a session that is never freed). Between 04:00 and 05:00, at most once a day per
# process, if it is above its limit (Rss+Swap) and nothing is streaming, stop it: master-process
# starts it again within seconds (meta-server: library away ~30 s; web-service: ~4 s; playback is
# not touched). On 2026-12-13 web-service (1.1 GB) got the whole stack OOM-killed.
META_MAX=$(( ${VC_META_MAX_MB:-250} * 1024 ))   # kB
WEB_MAX=$(( ${VC_WEB_MAX_MB:-250} * 1024 ))     # kB
declare -A trim_day=()
trim(){   # trim <process name> <limit in kB>
  local name=$1 max=$2 p="" q kb=0
  [ "$(date +%H)" = 04 ] && [ "$(date +%F)" != "${trim_day[$name]:-}" ] || return 0
  for q in $(pgrep -x "$name"); do [ "$(readlink /proc/$q/root)" = "$ROOT" ] && p=$q; done
  [ -n "$p" ] && kb=$(awk '/^(Rss|Swap):/{s+=$2} END{print s+0}' /proc/$p/smaps_rollup 2>/dev/null)
  [ "${kb:-0}" -gt "$max" ] || { trim_day[$name]=$(date +%F); return 0; }
  # streaming makes stream-relay log many lines a second; a handful (device lost/found) is not streaming
  [ "$(tail -n 3000 "$MLOG" 2>/dev/null | grep -c " stream-relay:")" -gt 20 ] && return 0   # retry later
  logger -t vc-ip-watch "$name uses $(( kb / 1024 )) MB (memory leak); restarting it"
  kill -TERM "$p"; trim_day[$name]=$(date +%F)
}
while true; do
  cap_log
  trim meta-server "$META_MAX"
  trim web-service "$WEB_MAX"
  # if the stack still died (e.g. OOM kill), bring it back instead of leaving it failed
  if systemctl -q is-failed vc-connector; then
    logger -t vc-ip-watch "vc-connector failed; restarting it"
    systemctl reset-failed vc-connector; systemctl start vc-connector
  fi
  # firmware update started from the Raumfeld app: our kexec stand-in left a request (see vc-up.sh)
  if [ -f "$ROOT/tmp/vc-update-request" ] && ! systemctl -q is-active vc-firmware-update; then
    logger -t vc-ip-watch "firmware update requested; running vc-update.sh"
    systemd-run --quiet --collect --unit vc-firmware-update /bin/bash "$TOOLS/vc-update.sh" --request
  fi
  IFACE=${FIXED_IFACE:-$(ip route 2>/dev/null | awk '/^default/{print $5; exit}')}
  ip=$(ip -4 -o addr show "${IFACE:-none}" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)
  [ -n "$ip" ] && ip="$IFACE $ip"
  if setup_ap; then sleep 15; continue; fi
  if [ -n "$ip" ] && [ "$ip" != "$last" ]; then
    if [ -n "$last" ]; then
      logger -t vc-ip-watch "IP of $IFACE changed: $last -> $ip; restarting vc-connector"
      systemctl restart vc-connector
    fi
    last="$ip"
  fi
  sleep 15
done
