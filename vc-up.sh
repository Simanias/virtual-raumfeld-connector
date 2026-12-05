#!/bin/bash
# Bring up the VIRTUAL Raumfeld device on the Pi — chroot + ConnMan D-Bus stub.
# Does NOT touch wlan0 (the real connmand is neutralised; the stub only provides D-Bus).
# Usage:  sudo bash /opt/virtualtools/vc-up.sh   (normally started by vc-connector.service)
set -u
TOOLS=${TOOLS:-/opt/virtualtools}      # system-wide location of these tools
# which device (VC_DEVICE in vc.conf): Connector 2 (HWID 9, a room) or Expand 2 (HWID 15, no audio).
# vc.conf also holds the audio output, chosen during installation: VC_CARD=<card name>, optional VC_CTL=<mixer>
if [ -f "$TOOLS/vc-device.sh" ]; then . "$TOOLS/vc-device.sh"
else [ -f "$TOOLS/vc.conf" ] && . "$TOOLS/vc.conf"; ROOT=${ROOT:-/opt/rfconnector}; HWID=9; VC_DEVICE=connector; VC_MODEL="Raumfeld Connector"; fi
AUDIO=1; [ "$VC_DEVICE" = expand ] && AUDIO=0          # an Expand has no audio: no renderer, sound card or volume
if [ "$AUDIO" = 1 ]; then   # --- audio output: from vc.conf, otherwise autodetect ---
card_ids(){ aplay -l 2>/dev/null | awk '/^card [0-9]+:/ && !/\[Loopback\]/{print $3}' | awk '!s[$0]++'; }   # never the ALSA loopback
card_kind(){ case "$(aplay -l 2>/dev/null | grep -m1 "^card [0-9]*: $1 " | tr 'A-Z' 'a-z')" in
  *hdmi*|*vc4*) echo hdmi;; *bcm2835*|*headphone*) echo onboard;; *) echo external;; esac; }
auto_card(){ local k c; for k in external onboard hdmi; do for c in $(card_ids); do
  [ "$(card_kind "$c")" = "$k" ] && { echo "$c"; return; }; done; done; }
# override: ALSADEV=hw:N / hw:NAME
if [ -n "${ALSADEV:-}" ]; then VC_CARD=${ALSADEV#hw:}; VC_CARD=${VC_CARD#CARD=}; fi
case "${VC_CARD:-}" in
  ''|auto) VC_CARD=$(auto_card) ;;
  *[!0-9]*) ;;                                           # already a name
  *) VC_CARD=$(aplay -l 2>/dev/null | awk -v n="$VC_CARD" '$1=="card" && $2==n":"{print $3; exit}') ;;
esac
if ! card_ids | grep -qx "${VC_CARD:-none}"; then
  echo "  !! chosen sound card '${VC_CARD:-}' not found — autodetecting"; VC_CARD=$(auto_card)
fi
ALSADEV="hw:$VC_CARD"
fi
SOCK="$ROOT/run/dbus/system_bus_socket"
STUB=$TOOLS/connman-stub.py; [ -f "$STUB" ] || STUB=/tmp/connman-stub.py
MLOG=/tmp/vc-master.log
PATHV=/usr/sbin:/usr/bin:/sbin:/bin
say(){ echo "== $* =="; }
# processes whose root is the chroot — safe to kill without ever hitting a host process
chroot_pids(){ local p; for p in /proc/[0-9]*; do [ "$(readlink "$p/root" 2>/dev/null)" = "$ROOT" ] && echo "${p#/proc/}"; done; }
chroot_kill(){ local pids; pids=$(chroot_pids); [ -n "$pids" ] && kill -"${1:-TERM}" $pids 2>/dev/null; return 0; }

[ "$(id -u)" = 0 ] || { echo "Run as root (sudo)."; exit 1; }

# --- detect network details (for the stub) ---
IFACE=$(ip route | awk '/^default/{print $5; exit}')
IPCIDR=$(ip -4 -o addr show "$IFACE" | awk '{print $4; exit}')
export VC_IFACE="$IFACE"
export VC_IP="${IPCIDR%/*}"
export VC_MAC="$(cat /sys/class/net/$IFACE/address)"
export VC_GW="$(ip route | awk '/^default/{print $3; exit}')"
export VC_NETMASK="$(python3 -c 'import ipaddress,sys;print(ipaddress.IPv4Network("0.0.0.0/"+sys.argv[1]).netmask)' "${IPCIDR#*/}")"
echo "  net: $VC_IFACE $VC_IP/$VC_NETMASK gw $VC_GW mac $VC_MAC"

say "1) mount pseudo filesystems"
for m in proc sys dev dev/pts run tmp; do mkdir -p "$ROOT/$m"; done
mountpoint -q "$ROOT/proc" || mount -t proc  proc  "$ROOT/proc"
mountpoint -q "$ROOT/sys"  || mount -t sysfs sys   "$ROOT/sys"
# a SEPARATE devtmpfs for the chroot — never 'mount --rbind /dev', a (lazy) unmount could otherwise
# drag the host's /dev along via mount propagation.
mountpoint -q "$ROOT/dev"     || mount -t devtmpfs devtmpfs "$ROOT/dev"
mountpoint -q "$ROOT/dev/pts" || mount -t devpts   devpts   "$ROOT/dev/pts" 2>/dev/null || true
mountpoint -q "$ROOT/run"  || mount -t tmpfs tmpfs "$ROOT/run"

say "2) neutralise connmand (wlan0 is left alone)"
[ -e "$ROOT/usr/sbin/connmand" ] && mv "$ROOT/usr/sbin/connmand" "$ROOT/usr/sbin/connmand.real" && echo "  renamed" || echo "  already neutralised"
# the rest of the firmware preparation also runs on every start, so a fresh firmware (vc-update.sh) gets it:
# model label shown in the app: "Raumfeld Connector" -> "Virtual Connector", "Raumfeld Expand" -> "Virtual Expand"
LIB="$ROOT/usr/lib/libraumfeld-1.0.so"; VLABEL="Virtual ${VC_MODEL#Raumfeld }"
if [ -f "$LIB" ] && ! grep -qa "$VLABEL" "$LIB"; then
  [ -f "$LIB.orig" ] || cp -a "$LIB" "$LIB.orig"
  python3 - "$LIB" "$VC_MODEL" "$VLABEL" <<'PY' && echo "  model label -> $VLABEL"
import sys
lib = sys.argv[1]; d = open(lib, "rb").read()
o, n = sys.argv[2].encode() + b"\x00", sys.argv[3].encode() + b"\x00\x00"     # same length
if o not in d: sys.exit(1)
open(lib + ".new", "wb").write(d.replace(o, n))
PY
  [ -f "$LIB.new" ] && chmod --reference="$LIB" "$LIB.new" && mv "$LIB.new" "$LIB"
fi
# no update block in /etc/hosts (it made the setup hang)
sed -i '/updates.raumfeld.com/d' "$ROOT/etc/hosts" 2>/dev/null || true
# firmware updates: the firmware boots its update kernel with kexec, which can't work on a Pi (and its
# fallback reboots the whole Pi). A stand-in hands the update to vc-update.sh (started by vc-ip-watch)
K="$ROOT/usr/sbin/kexec"
if [ -e "$K" ] && ! grep -q "vc-update-request" "$K" 2>/dev/null; then
  [ -e "$K.real" ] || mv "$K" "$K.real"
  printf '%s\n' '#!/bin/sh' \
    '# Virtual Connector: stands in for kexec (see vc-up.sh). Records the update request for vc-update.sh' \
    '# on the host and waits to be stopped by it, instead of letting the firmware reboot the Pi.' \
    'echo "$(date "+%F %T") $*" > /tmp/vc-update-request' \
    'while :; do sleep 3600; done' > "$K"
  chmod 755 "$K"; echo "  firmware updates handed to vc-update.sh"
fi

if [ "$AUDIO" = 1 ]; then   # steps 2b-3: the renderer and its sound card (not on an Expand)
say "2b) renderer wrapper (plays to a real ALSA device instead of the network stream)"
R="$ROOT/raumfeld/renderer"
[ -f "$R/renderer.bin" ] || mv "$R/renderer" "$R/renderer.bin"
# Connector 2 mode: the renderer identifies as a real Connector 2 (hardware id 9), so the EQ and LED
# settings from the app reach this device. A real Connector 2 always has a line-in, and the renderer then
# times its audio loop by that input. With an input on the same card as the output (e.g. a HiFiBerry
# DAC+ ADC) that is used and the device plays in sync with the rest of its room. Without one the renderer
# gets no line-in (--no-input): it then plays a fixed amount behind, which VC_DELAY_MS corrects (tune once
# by ear). VC_LINEIN=none: never use an input; VC_LINEIN=loopback: a silent input from the ALSA loopback
# instead — experimental, its offset differs from start to start.
# VC_MODE=basic keeps the renderer non-virtualised instead (no EQ/LED).
MODE=basic; CAP=""
if [ "${VC_MODE:-auto}" != basic ]; then
  if [ "${VC_LINEIN:-auto}" = none ]; then CAP=""
  elif [ "${VC_LINEIN:-auto}" = loopback ]; then
    [ -e /proc/asound/VCLoop ] || lsmod | grep -q "^snd_aloop " || \
      modprobe snd-aloop id=VCLoop index=7 pcm_substreams=1 timer_source="$VC_CARD.0.0" 2>/dev/null
    for i in 1 2 3 4 5; do [ -e /proc/asound/VCLoop ] && break; sleep 0.5; done
    [ -e /proc/asound/VCLoop ] && CAP="hw:VCLoop,1,0"
  elif arecord -l 2>/dev/null | grep -q "^card [0-9]*: $VC_CARD "; then CAP="hw:$VC_CARD"
  fi
  [ -n "$CAP" ] || [ -n "${VC_DELAY_MS:-}" ] || \
    echo "  note: no line-in — if this device plays behind its room, set VC_DELAY_MS in $TOOLS/vc.conf"
  python3 "$TOOLS/vc-renderer-libs.py" "$ROOT" "$R/vc-lib" $([ -n "$CAP" ] || echo --no-input) && MODE=connector2
fi
if [ "$MODE" = connector2 ]; then
  printf '#!/bin/sh\n# Connector 2 (hardware id 9) that plays to ALSA — see vc-renderer-libs.py\nLD_LIBRARY_PATH=/raumfeld/renderer/vc-lib exec /raumfeld/renderer/renderer.bin "$@"\n' > "$R/renderer"
  # the renderer's DSP chain: the firmware's own (with line-in) plus the EQ module, or a plain one without line-in
  X="$R/dsp-config/raumfeld-connector-2.xml"
  [ -f "$X.orig" ] || cp -a "$X" "$X.orig"
  python3 - "$X" "${CAP:+input}" <<'PY'
import re, sys
p = sys.argv[1]
# gain-correction (lowering the overall level when a band is boosted) is off: a boost should sound like a boost
EQ = ('<stereo-module id="user-eq" type="equalizer">\n      <parameter id="gain-correction">no</parameter>\n'
      '    </stereo-module>\n')
if sys.argv[2:] == ["input"]:
    t = open(p + ".orig").read()
    t = t.replace('<module id="output" type="output">', EQ + '    <module id="output" type="output">', 1)
    t = re.sub(r'<cable out="([^"]+)" in="output"/>',
               r'<cable out="\1" in="user-eq"/>\n    <cable out="user-eq" in="output"/>', t, count=1)
else:
    t = ('<dsp>\n  <modules>\n    <module id="stream-decoder" type="input"/>\n'
         '    <stereo-module id="timestretcher" type="timestretcher"/>\n    ' + EQ +
         '    <module id="output" type="output">\n      <parameter id="interleave-pattern">01</parameter>\n'
         '    </module>\n  </modules>\n  <cabling>\n    <cable out="stream-decoder" in="timestretcher"/>\n'
         '    <cable out="timestretcher" in="user-eq"/>\n    <cable out="user-eq" in="output"/>\n'
         '  </cabling>\n</dsp>\n')
try: same = open(p).read() == t
except OSError: same = False
if not same: open(p, "w").write(t)
PY
  echo "  Connector 2 mode (EQ + LED from the app), line-in: ${CAP:-none}"
else
  printf '#!/bin/sh\nunset RAUMFELD_VIRTUALISED_HARDWARE_ID\nexec /raumfeld/renderer/renderer.bin "$@"\n' > "$R/renderer"
  echo "  basic mode (no EQ/LED: VC_MODE=basic, or the renderer libraries could not be prepared)"
fi
chmod +x "$R/renderer"

say "3) ALSA default -> $ALSADEV ($(card_kind "$VC_CARD"))"
# volume control of this card: well-known names first, otherwise the first one with pvolume
pick_ctl(){ local c
  for c in Digital PCM Master Speaker Headphone; do
    amixer -c "$1" sget "$c" 2>/dev/null | grep -q "Capabilities:.*pvolume" && { echo "$c"; return; }
  done
  amixer -c "$1" scontents 2>/dev/null | awk '/^Simple mixer control/{n=$0} /Capabilities:.*pvolume/{sub(/^Simple mixer control \047/,"",n); sub(/\047,[0-9]+$/,"",n); print n; exit}'
}
[ -n "${VC_CTL:-}" ] || VC_CTL=$(pick_ctl "$VC_CARD")
if [ -n "$VC_CTL" ]; then
  OUT="hw:$VC_CARD"
  cat > "$ROOT/etc/asound.conf" <<EOF
pcm.!default { type plug; slave.pcm "hw:$VC_CARD" }
ctl.!default { type hw; card "$VC_CARD" }
EOF
else
  # no hardware volume (e.g. HDMI): insert a software volume "VC Volume"
  VC_CTL="VC Volume"; OUT="vcvol"
  cat > "$ROOT/etc/asound.conf" <<EOF
pcm.vcvol { type softvol; slave.pcm "plughw:$VC_CARD"; control { name "VC Volume"; card "$VC_CARD" } }
pcm.!default { type plug; slave.pcm "vcvol" }
ctl.!default { type hw; card "$VC_CARD" }
EOF
fi
if [ "$MODE" = connector2 ]; then
  # VC_DELAY_MS: extra output latency the renderer should allow for (hw_delay_ms, as a real device states
  # the latency of its own hardware) — e.g. when this device plays behind the rest of its room
  SLAVE="\"$OUT\""
  case "${VC_DELAY_MS:-0}" in
    ''|0) ;;
    *[!0-9]*) echo "  !! VC_DELAY_MS must be a number of milliseconds — ignored" ;;
    *) if [ "$OUT" = "hw:$VC_CARD" ]; then SLAVE="{ type hw; card \"$VC_CARD\"; hw_delay_ms $VC_DELAY_MS }"
       else echo "  !! VC_DELAY_MS needs a card with its own volume control — ignored"; fi ;;
  esac
  # a Connector 2 renderer plays to "raumfeld:<in bits>,<out bits>,<channels>,<card>,<device>,<delay>": the
  # firmware's own DSP plugin (it runs the renderer's DSP chain, with the EQ, right in front of the sound
  # card). Same definition as on a real device, but with our output as its slave instead of hw:<card>.
  cat >> "$ROOT/etc/asound.conf" <<EOF
pcm.raumfeld {
  @args [ INBITS OUTBITS OUTCHANNELS CARD DEVICE DELAY ]
  @args.INBITS.type = integer
  @args.OUTBITS.type = integer
  @args.OUTCHANNELS.type = integer
  @args.CARD.type = integer
  @args.DEVICE.type = integer
  @args.DELAY.type = integer
  type raumfeld
  in-bits \$INBITS
  out-bits \$OUTBITS
  out-channels \$OUTCHANNELS
  slave.pcm { type plug; slave.pcm $SLAVE }
}
EOF
  # the line-in (renamed from hw:0,0 to vc_cap in vc-renderer-libs.py) is the chosen card's own input
  [ -n "$CAP" ] && echo "pcm.vc_cap { type plug; slave.pcm \"$CAP\" }" >> "$ROOT/etc/asound.conf"
fi
echo "  volume control: $VC_CTL"
fi
# DNS: in the firmware /etc/resolv.conf is a symlink to ../tmp/resolv.conf (normally filled by connman);
# 'cp' refuses to write through such a dangling symlink, so fill the target directly.
mkdir -p "$ROOT/tmp"; cat /etc/resolv.conf > "$ROOT/tmp/resolv.conf" 2>/dev/null || true
[ -L "$ROOT/etc/resolv.conf" ] || cat /etc/resolv.conf > "$ROOT/etc/resolv.conf" 2>/dev/null || true

say "4) clean up old chroot processes (only processes INSIDE the chroot — the host is never touched)"
# NOTE: never use the firmware's init.d stop scripts: they do things like 'killall dbus-daemon', and
# from inside the chroot killall also sees the Pi's own dbus via /proc -> NetworkManager/WiFi drops out.
pkill -f "^python3 [^ ]*connman-stub.py" 2>/dev/null; pkill -f "^python3 [^ ]*vc-volume-bridge.py" 2>/dev/null
chroot_kill TERM; sleep 2; chroot_kill KILL
rm -f "$ROOT/run/dbus/system_bus_socket" "$ROOT/run/messagebus.pid" "$ROOT/var/run/messagebus.pid" "$ROOT/run/avahi-daemon/pid" 2>/dev/null || true

if [ "$AUDIO" = 1 ]; then
say "4b) check that the sound card opens"
# A DAC HAT can get stuck (e.g. the clock chip of a HiFiBerry DAC2 HD): the card is there, but every open
# fails with "Invalid argument", and the renderer — and with it the whole room — stays silent. A reboot
# doesn't help (the HAT keeps its power); re-binding its drivers re-initialises the chips over I2C.
dac_opens(){ timeout 5 aplay -q -D "plughw:CARD=$VC_CARD" -f S16_LE -r 44100 -c 2 -s 4410 /dev/zero >/dev/null 2>&1; }
dac_rebind(){ local n dev drv d dd m pass
  n=$(aplay -l 2>/dev/null | awk -v c="$VC_CARD" '$1=="card" && $3==c {sub(":", "", $2); print $2; exit}')
  dev=$(readlink -f "/sys/class/sound/card$n/device" 2>/dev/null); drv=$(readlink -f "$dev/driver" 2>/dev/null)
  [ -n "$n" ] && [ -d "$drv" ] || return 1
  case "$(basename "$(readlink -f "$drv/module" 2>/dev/null)")" in snd_usb_audio|"") return 1 ;; esac   # USB: unplug it
  echo -n "$(basename "$dev")" > "$drv/unbind" || return 1
  for pass in clk_ snd_soc_; do                 # clock chips first, then codecs (only audio drivers on I2C)
    for d in /sys/bus/i2c/devices/*-*; do
      m=$(basename "$(readlink -f "$d/driver/module" 2>/dev/null)"); dd=$(readlink -f "$d/driver" 2>/dev/null)
      case "$m" in "$pass"*) echo -n "$(basename "$d")" > "$dd/unbind"; echo -n "$(basename "$d")" > "$dd/bind" ;; esac
    done
  done
  echo -n "$(basename "$dev")" > "$drv/bind"; sleep 2
}
if [ "$(card_kind "$VC_CARD")" = hdmi ]; then echo "  (HDMI — not checked)"
elif dac_opens; then echo "  $VC_CARD opens"
else
  echo "  !! $VC_CARD does not open — re-initialising its drivers"
  if dac_rebind && dac_opens; then echo "  $VC_CARD opens again"
  else echo "  !! $VC_CARD still does not open: remove the Pi's power for 10 seconds (a reboot is not enough)"; fi
fi
fi

say "5) system dbus + avahi + hardwared (virtualised, HWID=$HWID)"
chroot "$ROOT" /usr/bin/env -i PATH=$PATHV RAUMFELD_VIRTUALISED_HARDWARE_ID=$HWID \
  G_FILENAME_ENCODING=UTF-8,ISO-8859-1 RAUMFELD_LOG_TARGET=buffers /bin/sh -lc '
    /etc/init.d/S30dbus start          >/dev/null 2>&1
    /etc/init.d/S50avahi-daemon start  >/dev/null 2>&1
    /etc/init.d/S85hardwared start     >/dev/null 2>&1
  '
for i in $(seq 1 20); do [ -S "$SOCK" ] && break; sleep 0.3; done
[ -S "$SOCK" ] && echo "  system bus OK" || { echo "  !! no system bus"; exit 1; }

say "6) start the connman stub on the chroot bus"
pkill -f "^python3 [^ ]*connman-stub.py" 2>/dev/null; sleep 1
setsid python3 "$STUB" "unix:path=$SOCK" </dev/null >/tmp/connman-stub.log 2>&1 &
for i in $(seq 1 20); do
  timeout 4 env DBUS_SYSTEM_BUS_ADDRESS="unix:path=$SOCK" dbus-send --system --dest=org.freedesktop.DBus \
    --print-reply /org/freedesktop/DBus org.freedesktop.DBus.NameHasOwner string:net.connman 2>/dev/null | grep -q true && break
  sleep 0.3
done
echo "  net.connman: $(timeout 4 env DBUS_SYSTEM_BUS_ADDRESS=unix:path=$SOCK dbus-send --system --dest=org.freedesktop.DBus --print-reply /org/freedesktop/DBus org.freedesktop.DBus.NameHasOwner string:net.connman 2>/dev/null | grep -o 'boolean.*')"

say "7) start master-process (UPnP announce on $IFACE)"
: > "$MLOG"
setsid chroot "$ROOT" /usr/bin/env -i PATH=$PATHV RAUMFELD_VIRTUALISED_HARDWARE_ID=$HWID \
  G_FILENAME_ENCODING=UTF-8,ISO-8859-1 RAUMFELD_LOG_TARGET=stderr HOME=/root /bin/sh -lc '
    eval $(dbus-launch --sh-syntax)
    /raumfeld/hardwared/hw-cli set-indication initializing 2>/dev/null
    /usr/bin/raumfeld-key-creator 2>&1 | tail -1
    cd /raumfeld/master-process
    exec ./master-process
  ' </dev/null >>"$MLOG" 2>&1 &

echo "  master-process started; takes ~25s to come up."

if [ "$AUDIO" = 0 ]; then
  echo; echo "Done. The $VLABEL shows up in the Raumfeld app (no audio: it can be the Raumfeld host)."; exit 0
fi
say "8) start the volume bridge (hardwared.Volume -> $VC_CARD/$VC_CTL)"
pkill -f "^python3 [^ ]*vc-volume-bridge.py" 2>/dev/null; sleep 1
BRIDGE=$TOOLS/vc-volume-bridge.py; [ -f "$BRIDGE" ] || BRIDGE=/tmp/vc-volume-bridge.py
VC_LEDS="${VC_LEDS:-1}" VC_SPANDB="${VC_SPANDB:-}" VC_MAXDB="${VC_MAXDB:-}" setsid python3 "$BRIDGE" "$VC_CARD" "$VC_CTL" </dev/null >/tmp/vc-volume-bridge.log 2>&1 &
echo "  volume bridge started ($BRIDGE, $VC_CARD / $VC_CTL)"

echo
echo "Done. The Virtual Connector shows up in the Raumfeld app (renameable),"
echo "audio -> $ALSADEV ($(card_kind "$VC_CARD")), volume via the app ($VC_CTL), $MODE mode."
