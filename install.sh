#!/bin/bash
# Virtual Raumfeld Connector / Expand — installer for Raspberry Pi OS 32-bit (armhf) Lite.
#
#   wget -qO- https://raw.githubusercontent.com/Simanias/virtual-raumfeld-connector/main/install.sh | sudo bash
#
# Runs Raumfeld firmware (userspace) in a chroot, as one of:
#   Connector  the Connector 2 firmware, with your own DAC as a full Raumfeld renderer (a room)
#   Expand     the Expand 2 firmware: no audio, a Raumfeld host for your whole system
# The firmware is fetched from Teufel's official update server during installation.
# Can enable a DAC overlay and then continue automatically after a reboot (--resume).
set -uo pipefail

REPO_RAW="${VC_REPO_RAW:-https://raw.githubusercontent.com/Simanias/virtual-raumfeld-connector/main}"
TOOLS=/opt/virtualtools
UPDATES_HOST="updates.raumfeld.com"
CONF="$TOOLS/install.conf"
RESUME_SVC=vc-install-resume
SRCDIR="$(cd "$(dirname "${BASH_SOURCE[0]:-/dev/null}")" 2>/dev/null && pwd || echo /dev/null)"
FILES="vc-device.sh connman-stub.py vc-up.sh vc-down.sh vc-master.sh vc-volume-bridge.py vc-renderer-libs.py vc-ip-watch.sh vc-setup.sh vc-update.sh"
SERVICES="vc-connector.service vc-ip-watch.service"
RESUME=0; [ "${1:-}" = "--resume" ] && RESUME=1
[ -n "${VC_DEBUG:-}" ] && set -x    # verbose trace for debugging

c(){ printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }
# ask <prompt> <default> [ENV_KEY] : an env var (if set) wins -> non-interactive/headless installs
ask(){ local p="$1" d="${2:-}" k="${3:-}" a=""; if [ -n "$k" ]; then eval "a=\${$k:-}"; [ -n "$a" ] && { echo "$a"; return; }; fi; if [ -r /dev/tty ]; then read -r -p "$p" a </dev/tty || true; fi; echo "${a:-$d}"; }
fetch(){ if [ -f "$SRCDIR/$1" ]; then cp -f "$SRCDIR/$1" "$2"; else curl -fsSL "$REPO_RAW/$1" -o "$2"; fi; }
bootcfg(){ [ -f /boot/firmware/config.txt ] && echo /boot/firmware/config.txt || echo /boot/config.txt; }
# sound cards by NAME (stable across reboots) + kind: external / onboard / hdmi
card_ids(){ aplay -l 2>/dev/null | awk '/^card [0-9]+:/ && !/\[Loopback\]/{print $3}' | awk '!s[$0]++'; }   # never the ALSA loopback
card_desc(){ aplay -l 2>/dev/null | grep -m1 "^card [0-9]*: $1 " | sed -E 's/^card [0-9]+: [^ ]+ \[([^]]*)\].*/\1/'; }
card_kind(){ case "$(aplay -l 2>/dev/null | grep -m1 "^card [0-9]*: $1 " | tr 'A-Z' 'a-z')" in
  *hdmi*|*vc4*) echo hdmi;; *bcm2835*|*headphone*) echo onboard;; *) echo external;; esac; }
auto_card(){ local k c; for k in external onboard hdmi; do for c in $(card_ids); do
  [ "$(card_kind "$c")" = "$k" ] && { echo "$c"; return; }; done; done; }
# Raumfeld host(s) on this network: SSDP search for the host's ConfigDevice (multicast)
find_hosts(){ python3 - <<'PY' 2>/dev/null
import socket, time
msg = "\r\n".join(["M-SEARCH * HTTP/1.1", "HOST: 239.255.255.250:1900", 'MAN: "ssdp:discover"', "MX: 2",
                   "ST: urn:schemas-raumfeld-com:device:ConfigDevice:1", "", ""]).encode()
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM, socket.IPPROTO_UDP)
s.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_TTL, 2); s.settimeout(0.5)
seen = set(); end = time.time() + 5
for _ in range(2):
    s.sendto(msg, ("239.255.255.250", 1900)); time.sleep(0.2)
while time.time() < end:
    try: data, addr = s.recvfrom(65535)
    except socket.timeout: continue
    if b"ConfigDevice" in data: seen.add(addr[0])
print(" ".join(sorted(seen)))
PY
}
host_name(){ curl -sL --max-time 4 "http://$1:47365/getHostInfo" 2>/dev/null | sed -n 's:.*<hostName>\(.*\)</hostName>.*:\1:p'; }
later(){ if [ "${SETUP:-app}" = auto ] || [ "${DEVICE:-}" = expand ]; then echo "sudo bash $TOOLS/vc-setup.sh \"$ROOM\""; else echo "sudo bash $TOOLS/vc-setup.sh --app"; fi; }

[ "$(id -u)" = 0 ] || { echo "Run as root:  sudo bash install.sh"; exit 1; }
mkdir -p "$TOOLS"

# ---------- Phase 1: choices + optional DAC overlay + reboot ----------
if [ "$RESUME" = 0 ]; then
  c "0) Checks + base packages"
  arch=$(dpkg --print-architecture 2>/dev/null || uname -m)
  case "$arch" in
    armhf|armv7l) echo "  arch $arch OK" ;;
    *) if grep -qs '^enabled' /proc/sys/fs/binfmt_misc/qemu-arm; then
         echo "  arch $arch: the ARM firmware runs through qemu (binfmt) — fine for an Expand, not for a Connector"
       else
         echo "  WARNING: expected 32-bit armhf, found '$arch' — the rootfs may not run (on x86, install qemu-user-static"
         echo "           on the machine itself, or on the Proxmox host for a container)"
       fi ;;
  esac
  apt-get update -qq && apt-get install -y -qq alsa-utils curl xz-utils python3-dbus python3-gi coreutils util-linux >/dev/null
  echo "  ok"

  c "1) Connector or Expand"
  echo "  1) Connector  a room: plays to this Pi's DAC (Raumfeld Connector 2)"
  echo "  2) Expand     no audio: the Raumfeld host for your whole system (Raumfeld Expand 2)"
  case "$(ask "Choice [1]: " 1 VC_DEVICE)" in 2|expand|Expand) DEVICE=expand ;; *) DEVICE=connector ;; esac
  echo "  selected: $DEVICE"

  CARD=""; OVERLAY=""
  if [ "$DEVICE" = expand ]; then :      # no audio output
  else
  c "1b) Choose audio output"
  if [ -n "${VC_CARD:-}" ]; then CARD="$VC_CARD"; echo "  (env) card $CARD"
  elif [ -n "${VC_OVERLAY:-}" ]; then OVERLAY="$VC_OVERLAY"; CARD=auto; echo "  (env) overlay $OVERLAY"
  else
    i=0; dflt=""; dflt_on=""
    echo "Available audio outputs:"
    for id in $(card_ids); do
      i=$((i+1)); kind=$(card_kind "$id")
      case $kind in onboard) lbl="onboard 3.5mm jack";; hdmi) lbl="HDMI (experimental)";; *) lbl="external DAC/USB";; esac
      printf "  %d) %-16s %s  [%s]\n" "$i" "$id" "$(card_desc "$id")" "$lbl"
      eval "opt_$i=card:$id"
      [ -z "$dflt" ] && [ "$kind" = external ] && dflt=$i
      [ -z "$dflt_on" ] && [ "$kind" = onboard ] && dflt_on=$i
    done
    [ "$i" = 0 ] && echo "  (none)"
    echo "Or enable a DAC HAT (turns on its overlay, followed by an automatic reboot):"
    for ov in "hifiberry-dacplusadc|HiFiBerry DAC+ ADC" "hifiberry-dacplus|HiFiBerry DAC+ / DAC+ Pro" \
              "hifiberry-dacplushd|HiFiBerry DAC+ HD / DAC2 HD" \
              "hifiberry-dac|HiFiBerry DAC (PCM5102A)" "hifiberry-digi|HiFiBerry Digi / Digi+" \
              "iqaudio-dacplus|IQaudio DAC+" "other|Other overlay (type it yourself)"; do
      i=$((i+1)); printf "  %d) %s\n" "$i" "${ov#*|}"; eval "opt_$i=overlay:${ov%%|*}"
    done
    : "${dflt:=${dflt_on:-1}}"                 # default: external DAC, otherwise onboard
    sel=$(ask "Choice [$dflt]: " "$dflt")
    eval "choice=\${opt_$sel:-}"
    case "$choice" in
      card:*)        CARD=${choice#card:} ;;
      overlay:other) OVERLAY=$(ask "Overlay name: " ""); CARD=auto ;;
      overlay:*)     OVERLAY=${choice#overlay:}; CARD=auto ;;
      *)             echo "  invalid choice — choosing automatically"; CARD=auto ;;
    esac
    echo "  selected: ${OVERLAY:+overlay $OVERLAY → }${CARD}"
  fi
  fi

  SETUP="${VC_SETUP:-app}"   # app = set up with the Raumfeld app, like a real device; auto = without the app
  # an Expand joins your system automatically; it becomes the host when you move the host to it in the app
  [ "$DEVICE" = expand ] && SETUP=auto
  if [ "$DEVICE" = expand ]; then
    ROOM="${VC_ROOM:-Virtual Expand}"
  elif [ "$SETUP" = auto ]; then
    c "2) Name"
    echo "This becomes the name of the room/player in the Raumfeld app (can also be changed later in the app)."
    ROOM=$(ask "Room name [Virtual Connector]: " "${VC_DEVNAME:-Virtual Connector}" VC_ROOM)
  else
    ROOM="${VC_ROOM:-Virtual Connector}"   # the room is chosen in the Raumfeld app during the setup
  fi
  DEVNAME="$ROOM"
  SYSID="${VC_SYSID:-}"      # normally empty: the device adopts the system-id from your host automatically

  c "2b) Find your Raumfeld host"
  REGISTER=1; HOSTIP=""
  found=$(find_hosts)
  if [ -n "$found" ]; then
    for ip in $found; do echo "  Raumfeld host found: $(host_name "$ip") ($ip)"; done
    HOSTIP=${found%% *}
  else
    echo "  No Raumfeld host found automatically on this network."
    HOSTIP=$(ask "IP address of your Raumfeld host (Enter = install without registering): " "" VC_HOST)
    if [ -z "$HOSTIP" ] || [ "$HOSTIP" = none ]; then
      REGISTER=0; HOSTIP=""
      echo "  continuing without registration — set it up later with:  $(later)"
    elif hn=$(host_name "$HOSTIP"); [ -n "$hn" ]; then
      echo "  $HOSTIP is a Raumfeld host ($hn) and reachable, but automatic discovery does NOT work."
      echo "  Raumfeld needs broadcast/multicast between the Pi and your Raumfeld devices. Check that they are on"
      echo "  the same network/subnet (same WiFi/VLAN, no guest network or client isolation) and that multicast"
      echo "  is not filtered (e.g. IGMP snooping / multicast enhancement settings on your router or access point)."
      ans=$(ask "Continue anyway and try to register? [y/N]: " "n")
      case "$ans" in y|Y|yes|YES) ;; *) REGISTER=0; echo "  continuing without registration.";; esac
    else
      echo "  !! No Raumfeld host answers at $HOSTIP (wrong IP, or the host is switched off)."
      ans=$(ask "Continue without registering? [Y/n]: " "y")
      case "$ans" in n|N|no|NO) echo "Aborted."; exit 1;; esac
      REGISTER=0
    fi
  fi

  # keep the choices for the resume after the reboot
  { echo "DEVICE=$(printf %q "$DEVICE")"; echo "DEVNAME=$(printf %q "$DEVNAME")"; echo "ROOM=$(printf %q "$ROOM")"; echo "SYSID=$(printf %q "$SYSID")"
    echo "SETUP=$(printf %q "$SETUP")"
    echo "CARD=$(printf %q "$CARD")"; echo "OVERLAY=$(printf %q "$OVERLAY")"
    echo "REGISTER=$(printf %q "$REGISTER")"; echo "HOSTIP=$(printf %q "$HOSTIP")"; } > "$CONF"

  BC=$(bootcfg)
  # with a DAC (HAT overlay or external/USB card) switch off the onboard jack, unless VC_KEEP_ONBOARD=1
  if [ "$DEVICE" != expand ] && [ -z "${VC_KEEP_ONBOARD:-}" ] && { [ -n "$OVERLAY" ] || { [ "$CARD" != auto ] && [ "$(card_kind "$CARD")" = external ]; }; }; then
    if grep -q "^dtparam=audio=on" "$BC"; then sed -i 's/^dtparam=audio=on/dtparam=audio=off/' "$BC"
    elif ! grep -q "^dtparam=audio=" "$BC"; then echo "dtparam=audio=off" >> "$BC"; fi
    echo "  onboard audio switched off in $BC (you are using a DAC; takes effect after the next reboot)"
  fi
  if [ -n "$OVERLAY" ] && grep -q "^dtoverlay=$OVERLAY" "$BC"; then
    echo "  overlay $OVERLAY is already in $BC — no reboot needed."; OVERLAY=""
  fi
  if [ -n "$OVERLAY" ]; then
    c "3) Enable DAC overlay ($OVERLAY) + reboot"
    echo "dtoverlay=$OVERLAY" >> "$BC"
    echo "  overlay added to $BC."
    # resume service that finishes the installation after the reboot
    cat > /etc/systemd/system/$RESUME_SVC.service <<EOF
[Unit]
Description=Virtual Connector installer resume
After=network-online.target
Wants=network-online.target
ConditionPathExists=$CONF
[Service]
Type=oneshot
TimeoutStartSec=infinity
ExecStartPre=/bin/sleep 15
ExecStart=/bin/bash -c 'curl -fsSL $REPO_RAW/install.sh | bash -s -- --resume'
[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload; systemctl enable $RESUME_SVC >/dev/null 2>&1
    echo "  the installation continues automatically after the reboot. Rebooting in 5s..."
    [ "$SETUP" = auto ] || echo "  When it is done the WiFi \"Raumfeld Setup\" appears: add the device in the Raumfeld app."
    sleep 5; reboot; exit 0
  fi
fi

# ---------- Phase 2: install (inline, or via the resume after the reboot) ----------
[ -f "$CONF" ] && . "$CONF"
: "${DEVICE:=connector}"; : "${DEVNAME:=Virtual Connector}"; : "${ROOM:=$DEVNAME}"; : "${SYSID:=}"; : "${CARD:=}"
: "${OVERLAY:=}"; : "${REGISTER:=1}"; : "${HOSTIP:=}"; : "${SETUP:=app}"
if [ "$DEVICE" = expand ]; then ROOT=/opt/rfexpand; HWID=15; MODEL="Expand 2"
else ROOT=/opt/rfconnector; HWID=9; MODEL="Connector 2"; fi
if [ "$DEVICE" = expand ]; then
  printf 'VC_DEVICE=expand\n' > "$TOOLS/vc.conf"
  echo "  Expand (no audio) -> $TOOLS/vc.conf"
else
# store the chosen audio output by card NAME (after an overlay choice: the new DAC after the reboot)
case "$CARD" in
  ''|auto)  CARD=$(auto_card) ;;
  *[!0-9]*) ;;
  *)        CARD=$(aplay -l 2>/dev/null | awk -v n="$CARD" '$1=="card" && $2==n":"{print $3; exit}') ;;
esac
[ -n "$CARD" ] || CARD=$(auto_card)
# the name must be an ALSA card id from 'aplay -l' (e.g. sndrpihifiberry) — not an overlay or driver name
if ! card_ids | grep -qx "$CARD"; then
  echo "  sound card '$CARD' not found — choosing automatically"; CARD=$(auto_card)
fi
# VC_MAXDB = level at app volume 100: -6 dB brings the DAC in line with other Raumfeld rooms
printf 'VC_CARD=%q\nVC_MAXDB=%q\n' "$CARD" "${VC_MAXDB:--6}" > "$TOOLS/vc.conf"
echo "  audio output: $CARD ($(card_kind "$CARD")) -> $TOOLS/vc.conf"
fi

c "4) Packages + firmware ($MODEL / HWID $HWID) from Teufel"
apt-get install -y -qq python3-dbus python3-gi xz-utils curl alsa-utils >/dev/null 2>&1 || true
if [ -d "$ROOT/raumfeld" ]; then echo "  rootfs already present — skipping."; else
  mkdir -p "$ROOT"
  hash=$(curl -fsSL "https://$UPDATES_HOST/$HWID.updates" | tr -d '[] \t\r' | head -1)
  [ -n "$hash" ] || { echo "  could not read the firmware index"; exit 1; }
  echo "  blob $hash — downloading + extracting ..."
  curl -fsSL "https://$UPDATES_HOST/$hash" | xz -d | tar -x -C "$ROOT"
fi

c "5) Tooling + services"
for f in $FILES; do fetch "$f" "$TOOLS/$f"; done
chmod +x "$TOOLS"/*.sh
for s in $SERVICES; do fetch "$s" "/etc/systemd/system/$s"; done

c "6) Name"
mkdir -p "$ROOT/var/raumfeld-1.0"
printf '[GLOBAL]\nrenderer-name=%s\n' "$DEVNAME" > "$ROOT/var/raumfeld-1.0/renderer-config.ini"
# the model label, the hosts clean-up and the firmware-update hook are applied by vc-up.sh on every start

c "7) Enable services"
systemctl daemon-reload; systemctl enable vc-connector vc-ip-watch >/dev/null 2>&1 || true
# WiFi power save off: a sleeping radio misses broadcasts (ARP/SSDP), so the Pi becomes hard to reach
if [ -z "${VC_KEEP_WIFI_POWERSAVE:-}" ] && [ -d /etc/NetworkManager/conf.d ]; then
  printf '# Virtual Connector: keep the WiFi radio awake so the Pi stays reachable (2 = disable power save)\n[connection]\nwifi.powersave = 2\n' \
    > /etc/NetworkManager/conf.d/wifi-powersave-off.conf
  systemctl reload NetworkManager 2>/dev/null || true
  for w in /sys/class/net/*/wireless; do [ -d "$w" ] || continue
    w=${w%/wireless}; iw dev "${w##*/}" set power_save off 2>/dev/null || true; done
  echo "  WiFi power save switched off (VC_KEEP_WIFI_POWERSAVE=1 to keep it)"
fi

c "8) Join your Raumfeld system (the system-id is adopted automatically from your Raumfeld host)"
APPSETUP=0
if [ -f "$ROOT/var/raumfeld-1.0/device-role.json" ]; then
  echo "  already registered — skipping"
elif [ "$REGISTER" != 1 ]; then
  echo "  skipped (no Raumfeld host) — set it up later with:  $(later)"
elif [ "$SETUP" != auto ]; then
  echo "  with the Raumfeld app — the setup starts at the end of the installation"; APPSETUP=1
else
  [ -n "$HOSTIP" ] && echo "  host: $(host_name "$HOSTIP") ($HOSTIP)"
  bash "$TOOLS/vc-setup.sh" "$ROOM" "$SYSID" \
    || echo "  (registration not confirmed — retry later:  sudo bash $TOOLS/vc-setup.sh \"$ROOM\")"
fi

c "9) Start the persistent stack (via systemd — survives the installer/resume)"
systemctl start vc-connector 2>/dev/null || true
systemctl start vc-ip-watch 2>/dev/null || true
sleep 10

# clean up the resume service
systemctl disable $RESUME_SVC >/dev/null 2>&1 || true; rm -f /etc/systemd/system/$RESUME_SVC.service; systemctl daemon-reload 2>/dev/null || true

c "DONE"
IP=$(ip -4 -o addr show "$(ip route|awk '/^default/{print $5;exit}')" 2>/dev/null | awk '{print $4}' | cut -d/ -f1)
if [ "$DEVICE" = expand ]; then
  echo "Virtual Expand is running (IP ${IP:-?}) and starts automatically after a reboot."
  echo "To make it your Raumfeld host: in the Raumfeld app, change the host configuration and pick the"
  echo "Raumfeld Expand (switch a real Expand off first, the app shows both under the same name)."
  echo "TIP: give the Pi a fixed IP (DHCP reservation) and a cable: your whole Raumfeld system depends on its host."
  exit 0
fi
echo "Virtual Connector '$DEVNAME' is running (IP ${IP:-?}), audio -> $CARD ($(card_kind "$CARD")), starts automatically after a reboot."
echo "Different audio output later? Change VC_CARD in $TOOLS/vc.conf and run: sudo systemctl restart vc-connector"
echo "TIP: give the Pi a fixed IP (DHCP reservation) to avoid rediscovery hiccups."
if [ "$APPSETUP" = 1 ]; then
  echo
  # last step: the access point may take the Pi (and an SSH session over WiFi) off the network
  bash "$TOOLS/vc-setup.sh" --app || echo "  (setup mode could not be started — retry with:  sudo bash $TOOLS/vc-setup.sh --app)"
fi
