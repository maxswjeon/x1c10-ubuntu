#!/usr/bin/env bash
# Stop the 5G modem from waking the laptop while it sleeps.
#
#   bash no-wake.sh        turn modem wake-ups off, now and after reboots
#   bash no-wake.sh undo   allow them again
#
# Mobile data itself is not changed. The modem just can't wake a sleeping laptop.
set -euo pipefail

RULE=/etc/udev/rules.d/90-modem-no-wake.rules
MODEM=/sys/bus/pci/devices/0000:08:00.0   # as on the X1 Carbon Gen 10
PORT=/sys/bus/pci/devices/0000:00:1c.0   # the slot that holds only the modem

die() { echo "STOP: $*" >&2; exit 1; }

[ "$(id -u)" -ne 0 ] || die "Run this without sudo. It asks for your password itself."
[ "$(cat "$MODEM/vendor" "$MODEM/device" 2>/dev/null | tr -d '\n')" = 0x14c30x4d75 ] || die "The modem is not at $MODEM."
[ -d "$PORT/${MODEM##*/}" ] || die "The modem is not in the slot $PORT."

case "${1:-}" in
    "")
        value=disabled
        sudo tee "$RULE" >/dev/null <<'RULES'
# Keep the 5G modem from waking the laptop. Made by no-wake.sh.
ACTION!="remove", SUBSYSTEM=="pci", KERNEL=="0000:08:00.0", ATTR{vendor}=="0x14c3", ATTR{device}=="0x4d75", ATTR{power/wakeup}="disabled"
ACTION!="remove", SUBSYSTEM=="pci", KERNEL=="0000:00:1c.0", ATTR{vendor}=="0x8086", ATTR{device}=="0x51b8", ATTR{power/wakeup}="disabled"
RULES
        ;;
    undo)
        value=enabled
        sudo rm -f "$RULE"
        ;;
    *) die "Use: bash $0 [undo]" ;;
esac

sudo udevadm control --reload
for d in "$MODEM" "$PORT"; do
    echo "$value" | sudo tee "$d/power/wakeup" >/dev/null
    [ "$(cat "$d/power/wakeup")" = "$value" ] || die "$d did not change."
done
echo "Done. Modem wake-ups are now $value."
