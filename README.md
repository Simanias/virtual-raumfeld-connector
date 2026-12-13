# Virtual Raumfeld Connector

Run the Raumfeld **Connector** firmware (userspace) in a chroot on a Raspberry Pi, so the Pi — with
its **own DAC** — shows up as a full Raumfeld renderer/room in the Raumfeld app and compatible with Raumfeld multiroom.

Or run the Raumfeld **Expand** firmware instead: a Pi without audio that can be the **host** of your
Raumfeld system (see [Virtual Expand](#virtual-expand-a-raumfeld-host)).

## Install (Raspberry Pi OS 32-bit Lite; an Expand also in an x86 container)
```bash
wget -qO- https://raw.githubusercontent.com/Simanias/virtual-raumfeld-connector/main/install.sh | sudo bash
```
The installer first asks whether the Pi becomes a **Connector** (a room) or an **Expand** (a host, see
[Virtual Expand](#virtual-expand-a-raumfeld-host)). For a Connector it then asks the **audio output**: an external/USB DAC, the onboard 3.5 mm jack,
HDMI, or enable a DAC HAT overlay (then it reboots once and continues by itself). With a DAC the onboard
jack is switched off; set `VC_KEEP_ONBOARD=1` to keep it. The choice is stored by card *name*, so it
survives card renumbering.

Before anything is changed, the installer looks for your **Raumfeld host** on the network (SSDP) and shows
it, e.g. `Raumfeld host found: Raumfeld Soundbar (192.168.1.41)`. If none is found it asks for the host's
IP address to diagnose the problem: a host that is reachable but not discoverable means broadcast/multicast
is blocked between the Pi and your Raumfeld devices (different subnet/VLAN, guest WiFi / client isolation,
IGMP snooping or "multicast enhancement" on the router/access point). Raumfeld itself only finds the host
via broadcast/multicast, so that has to be fixed — entering an IP cannot replace it. Press Enter to install
without setting it up and do that later (see below).

### Setting it up with the Raumfeld app
At the end of the installation the Pi goes into setup mode, **like a real Raumfeld device**: it opens the
WiFi **"Raumfeld Setup"**. In the Raumfeld app you add a device, connect to "Raumfeld Setup" when asked,
choose **LAN or WiFi** (the app shows the WiFi networks the Pi can see) and pick a **room — new or
existing**, so two devices can share a room. The system-id is taken over from your Raumfeld host.
After that everything runs and **starts automatically on reboot**.

- The access point needs **NetworkManager** on the Pi (the default on Raspberry Pi OS since Bookworm);
  without it, install with `VC_SETUP=auto`.
- A Pi that only has WiFi is off the network during the setup (its WiFi is the access point), just like a
  real device, and SSH drops. If the setup is not finished within 15 minutes, its own WiFi connection
  comes back.
- To set it up again later (another room, another network): `sudo bash /opt/virtualtools/vc-setup.sh --app`
  — the equivalent of the setup button.
- Without the app: install with `VC_SETUP=auto` (and optionally `VC_ROOM="<name>"`); the installer then
  asks for a room name and registers the Pi as a new room by itself, as earlier versions did.

In the app the device shows up with model **Virtual Connector**; its player follows the standard Raumfeld
naming, `Connector <room name>` (like `Speaker Bar` or `Connector Kitchen`).

Headless/non-interactive: `VC_DEVICE=connector|expand`, `VC_CARD=<card name>` or `VC_OVERLAY=<overlay>`, `VC_SETUP=app|auto`,
`VC_ROOM="<name>"` (with `auto`), `VC_HOST=<ip>|none` (only used when auto-discovery fails; `VC_DEBUG=1`
for a trace).

## Virtual Expand (a Raumfeld host)
The Raumfeld system runs on one device, the **host**: it keeps the rooms and settings, indexes your music
library and passes every stream on to the devices in a room. Any Raumfeld device can be the host, and
Teufel's **Expand** is a device built just for that, with no audio of its own. A Virtual Expand runs the
Expand 2 firmware (hardware id 15) on a Pi: a wired host with plenty of memory, whose logs you can read.

- Install: choose **Expand** in the installer (or `VC_DEVICE=expand`). No sound card is needed. The firmware
  goes to `/opt/rfexpand`, and `vc.conf` gets `VC_DEVICE=expand`.
- If the installer finds your Raumfeld host, the Pi joins your system as an ordinary device by itself.
  The app's setup isn't needed for that, and isn't offered for it either.
- **Make it the host** in the Raumfeld app: change the host configuration and pick the **Raumfeld Expand**.
  The app shows it with the name of the real device type, so **switch a real Expand off first** if you
  have one: otherwise there are two with the same name. The host list only shows devices that are
  already in your system.
- Give it a **cable** and a fixed IP: your whole Raumfeld system depends on its host.
- A real Expand also extends your WiFi with a network of its own (shown in the app with its name, password
  and channel). The Pi doesn't: it tells the firmware that network is up but starts nothing, so those
  settings have no effect.
- A Pi is either a Connector or an Expand, not both: they are two separate firmwares.
- Logs: `/tmp/vc-master.log` (all host processes: config service, music library, stream relay). A
  host logs about 1 GB a day, so `vc-ip-watch` keeps it under 20 MB (`VC_LOG_MAX_MB`), plus the older
  half in `vc-master.log.1`. The Connector's log is kept small the same way.

- Two of Teufel's host processes **leak memory**, even when nothing plays:
  - the music library (`meta-server`): about 45 MB a day;
  - the web service (`web-service`, port 47365): about 150 MB a day when something polls its `/ping`
    without a session, as Music Assistant does every 3.5 seconds — every request opens a new session
    that is never freed. Left alone it fills 1 GB in under a week, and the kernel then kills the whole
    host stack (out of memory).

  Between 04:00 and 05:00, if one of them has grown past 250 MB (memory plus swap; `VC_META_MAX_MB` and
  `VC_WEB_MAX_MB` in `vc.conf`) and nothing is streaming, `vc-ip-watch` stops it and master-process
  starts it again within seconds. The library is then unavailable for about 30 seconds, the web service
  for about 4; rooms, playback and the rest of the host carry on. Should the stack still die,
  `vc-ip-watch` starts `vc-connector` again instead of leaving it failed.
- Firmware updates, rollback and `vc-down.sh` work as for the Connector; the folders are `/opt/rfexpand`,
  `/opt/rfexpand.prev`.

### In a Proxmox container (x86)
An Expand has no audio, so it doesn't need a Pi: it also runs in a container on an x86 server, with the
ARM firmware translated by qemu. Tested on Proxmox VE 9 with a Debian 12 container:

1. On the Proxmox host: `apt install qemu-user-static` (registers ARM binaries with the kernel, for the
   host and all containers).
2. Create a **privileged** container with `features: nesting=1,mount=cifs` (the firmware mounts your
   music share itself), on the same bridge as your Raumfeld devices, with a fixed IP. 2 cores and 1 GB is
   more than enough: idle, the firmware uses about 200 MB and hardly any CPU.
3. In the container: `VC_DEVICE=expand bash install.sh` (or run the one-line install and choose Expand).

The container has no WiFi; the firmware logs that it uses a dummy WiFi address for its device secret
instead, and runs and joins your system as normal.

## Firmware & copyright
This repo contains **only our own tooling** — no Teufel firmware. On install, the Connector or Expand firmware is
fetched **directly from Teufel's official update server** (`updates.raumfeld.com`, hardware id 9 or 15) and
the rootfs is extracted locally. We don't redistribute protected firmware; every user obtains it themselves.

## How it works
- Universal AM33xx rootfs (armhf) in a chroot at `/opt/rfconnector` (an Expand: `/opt/rfexpand`).
- `hardwared`/`master-process` run **virtualised** (`RAUMFELD_VIRTUALISED_HARDWARE_ID=9`, an Expand 15;
  no MCU/STA350).
- A **ConnMan D-Bus stub** (`connman-stub.py`) replaces the firmware's own `connmand` and translates to
  the Pi's NetworkManager: it reports the real cable and WiFi networks, starts the "Raumfeld Setup" access
  point when the firmware asks for it, and connects to the WiFi network chosen in the app. Outside a
  setup it never changes the Pi's network. Installs from before the app setup keep working: their
  connection is still reported the way it was then. An Expand's WiFi extender network is reported as up
  but not started; the brief LAN reconnect a real Expand does when it bridges that network is simulated,
  because the firmware waits for it (e.g. when it becomes the host).
- The **renderer** runs as a real Connector 2 (hardware id 9) but plays to a normal ALSA device (your
  DAC) instead of the virtual network sound card. For that it loads private, patched copies of two
  firmware libraries (`vc-renderer-libs.py`); the other firmware processes keep the originals.
- Audio goes through the firmware's own **DSP plugin** (`pcm.raumfeld`, as on a real device) with your DAC
  as its output. That is where the EQ runs, right in front of the sound card.
- A **bridge** maps the app volume (`hardwared.Volume`) to your DAC's ALSA mixer, and the app's LED
  switch to the Pi's own ACT/PWR LEDs (`VC_LEDS=0` in `vc.conf` leaves them alone). A LED on a DAC HAT
  has no switch of its own (see the table below).
- Because the renderer identifies as a Connector 2, the app's **EQ** and **LED** settings reach the Pi
  (see [Settings in the app](#settings-in-the-app)). This works with any sound card. A real Connector 2
  always has a line-in, and the renderer times its audio by it. With an input on the same card as the
  output (e.g. a HiFiBerry DAC+ ADC) the renderer uses it, and the device plays **in sync** with the rest
  of its room — this is the best choice of DAC. Without an input it runs without a line-in and plays a
  **fixed** amount behind; set `VC_DELAY_MS` once to correct that (see [Managing it](#managing-it)).
  `VC_MODE=basic` in `vc.conf` switches all this off: the renderer then runs as a plain device and only
  volume/mute work.
- The setup is the firmware's own: a simulated setup button starts its setup state machine (access point,
  network choice, room). `VC_SETUP=auto` uses the AP-less path instead (`PreconfiguredSetupController` +
  the built-in `SimulatedCalloutServer`).
- Chroot processes are only ever stopped by their `/proc/<pid>/root`: the firmware's own init scripts use
  `killall`, which would also hit the Pi's own dbus and take WiFi down.
- An **IP watcher** restarts the stack if the IP changes (self-healing); a **static IP** (DHCP reservation)
  is recommended.
- The installer switches **WiFi power save off** (NetworkManager, `wifi.powersave = 2`) so the Pi stays
  reachable; install with `VC_KEEP_WIFI_POWERSAVE=1` to leave it alone.

## Settings in the app
The app shows all settings of a real Connector 2. They are shown by device type and can't be hidden
individually; the ones that need Connector hardware simply do nothing on the Pi.

| Setting | On the Pi |
|---|---|
| Volume / mute | ✅ Works — the card's volume control (or a software volume) |
| EQ (bass / mid / treble) | ✅ Works — in the firmware's DSP plugin in front of the DAC, ±6 dB, audible immediately. The firmware's gain correction (lowering the overall level when a band is boosted) is off, so a large boost at full volume can clip |
| LED | ✅ Works — the Pi's own ACT (green) / PWR (red) LEDs, also off in standby (eco mode). A LED on a DAC HAT has no switch of its own: on a HiFiBerry DAC+ ADC it stays on while the DAC is in use and goes off in standby |
| Eco mode / standby timer | ✅ Works — the device goes into standby and wakes up when you play something. It saves no power on the Pi: the DAC stays on |
| Fixed clock | ⚪ Accepted by the firmware (it briefly reopens the sound card), but it is meant for the Connector's optical output — no audible effect on a DAC |
| Maximum sample rate | ⚪ No effect — the source rate is played unchanged (e.g. 44.1 or 192 kHz). A DAC that can't handle a rate still works: ALSA converts it automatically |
| Line-in / line-in boost | ⚪ No effect — line-in is not supported (a card's input is only used internally, for the renderer's timing) |
| Power button behaviour | ⚪ No effect — the Pi has no power button |

With `VC_MODE=basic` only volume/mute works; the EQ and LED settings don't reach the Pi.

To see what is playing: `cat /proc/asound/card0/pcm0p/sub0/hw_params` shows the rate sent to the DAC
(the format is always 32-bit, the renderer's output format).

## Rooms, players and Spotify
- Every Raumfeld room has its own player on the host, named after the room (e.g. `Marshall`); every device
  also has its own player (`Connector <room>`). To play on a whole room — in sync when it has more than one
  device — play to the **room**: in the Raumfeld app, or the room's player in other apps (Music Assistant,
  Home Assistant, DLNA apps). A device's own player plays on that one Pi only. Apps that find players via
  DLNA may list both.
- **Spotify Connect**: with Raumfeld's Spotify mode set to *single room* every device appears in Spotify on
  its own — numbered when a room has more than one (`Marshall 1`, `Marshall 2`) — and plays on that device
  only; the firmware does this for real Teufel devices too. Set the Spotify mode to *multiroom* in the
  Raumfeld app to get one Spotify device per room that plays on all its devices.

## Firmware updates
Update the Raumfeld system in the app as usual: the Virtual Connector updates along with your other
devices. A real device boots an update kernel (kexec) to flash itself, which can't work on a Pi — the
firmware would end up rebooting the whole Pi. So `vc-up.sh` replaces the firmware's `kexec` with a
stand-in that hands the update to `vc-update.sh` (started by the IP watcher). That checks the update file
(its SHA-256), extracts the new firmware next to the current one, carries over the device's identity and
settings (`var/raumfeld-1.0`), swaps the folders and restarts — about 30 seconds of silence. The previous
firmware is kept in `/opt/rfconnector.prev`.

- Manually: `sudo bash /opt/virtualtools/vc-update.sh` (newest firmware from Teufel's server),
  `--check` (download, extract and check only) or `--rollback` (back to the previous firmware).
- Installs from before this mechanism: update the tools first (re-run the installer) — otherwise the
  firmware's own update path runs.

## Components
`install.sh` · `vc-device.sh` · `vc-up.sh` / `vc-down.sh` · `vc-master.sh` · `connman-stub.py` · `vc-volume-bridge.py` · `vc-renderer-libs.py` ·
`vc-ip-watch.sh` · `vc-setup.sh` · `vc-update.sh` · `vc-connector.service` · `vc-ip-watch.service` · `extract-connector-rootfs.sh`

## Managing it
- Start/stop: `sudo systemctl start|stop vc-connector`
- Volume: via the app. The bridge picks the card's own volume control (e.g. `Digital` on a HiFiBerry,
  `PCM` on the onboard jack) or adds a software volume when there is none (HDMI). App volume 1–100 is
  mapped linearly in dB: 100 = `VC_MAXDB`, spanning `VC_SPANDB` (default 50 dB) down to 1. The installer
  sets `VC_MAXDB=-6`, which matched other Raumfeld rooms on a HiFiBerry DAC+ ADC. Louder or quieter than
  your other rooms? Change it in `/opt/virtualtools/vc.conf` (0 = the DAC's full level) and restart
  `vc-connector`.
- Logs: `/tmp/vc-master.log`, `/tmp/connman-stub.log`, `/tmp/vc-volume-bridge.log`
- Set up again (another room or network, or after deleting it in the app):
  `sudo bash /opt/virtualtools/vc-setup.sh --app`, then add it in the Raumfeld app.
  Without the app: `sudo bash /opt/virtualtools/vc-setup.sh "Room name"` (always a new room).
- Plays behind the other devices in its room? Expected with a DAC **without an input**: set
  `VC_DELAY_MS=<ms>` in `/opt/virtualtools/vc.conf` and restart `vc-connector` — the renderer then plays
  that much earlier. Tune it by ear; the offset is the same at every start, so one value keeps working
  (a Pi 4 with a HiFiBerry DAC2 HD: 1675). With an input (e.g. DAC+ ADC) no correction is needed.
  `VC_LINEIN=loopback` gives such a card a silent input from the ALSA loopback instead; experimental — its
  offset differs from start to start, so `VC_DELAY_MS` can't fix it.
- A Pi with a cable is used on the cable only: while one is connected, `connman-stub.py` switches the
  WiFi client connection off (it comes back when the cable goes, and the setup access point still works).
  On both, in the same network, the Raumfeld host may reach it over WiFi.
- No sound at all, and the room it's in stays silent too? At every start `vc-up.sh` checks that the sound
  card opens; if not (a stuck DAC HAT, e.g. the clock chip of a HiFiBerry DAC2 HD), it re-binds the card's
  drivers, which re-initialises its chips over I2C — so try `sudo systemctl restart vc-connector`. If the
  log (`journalctl -u vc-connector`) then says the card still doesn't open, remove the Pi's power for
  10 seconds: a reboot keeps the HAT powered. A device that can't play blocks its whole room.
- Change the audio output: set `VC_CARD` in `/opt/virtualtools/vc.conf` to a card name from `aplay -l`
  (e.g. `sndrpihifiberry`, `Headphones`) and run `sudo systemctl restart vc-connector`.

## ⚠️ Notes
- Firmware updates: see [Firmware updates](#firmware-updates).
- Reverse-engineering / interoperability for personal use; not affiliated with Teufel/Raumfeld.
