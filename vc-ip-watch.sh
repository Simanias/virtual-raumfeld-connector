#!/bin/bash
# Self-healing: restart the Virtual Connector stack as soon as the IP of the network interface
# changes (DHCP change). The renderer/master-process bind their UPnP/SSDP to the IP that was valid
# at start-up; if it changes they are bound to a dead address -> SSDP/subscribe errors and the
# device disappears from the app/HA/MA. This watcher then restarts vc-connector, which binds to the
# current IP again. With a FIXED IP nothing changes, so it never restarts anything.
# It also keeps /tmp/vc-master.log small (a host logs ~1 GB a day; on a Pi /tmp is RAM).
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
while true; do
  cap_log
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
