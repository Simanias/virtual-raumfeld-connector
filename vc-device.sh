# Sourced by the vc-* scripts: which Raumfeld device this Pi is (vc.conf: VC_DEVICE=connector|expand).
#   connector  a Raumfeld Connector 2 (hardware id 9): a room that plays to the Pi's sound card
#   expand     a Raumfeld Expand 2 (hardware id 15): no audio — a Raumfeld host for the whole system
TOOLS=${TOOLS:-/opt/virtualtools}
[ -f "$TOOLS/vc.conf" ] && . "$TOOLS/vc.conf"
case "${VC_DEVICE:-connector}" in
  expand) VC_DEVICE=expand;    HWID=15; VC_MODEL="Raumfeld Expand";    ROOT=${ROOT:-/opt/rfexpand} ;;
  *)      VC_DEVICE=connector; HWID=9;  VC_MODEL="Raumfeld Connector"; ROOT=${ROOT:-/opt/rfconnector} ;;
esac
