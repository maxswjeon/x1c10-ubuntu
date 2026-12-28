#!/usr/bin/env bash
# Bring the 5G modem back when it restarted itself, for example after a long sleep.
#
#   bash after-sleep.sh        install the rule, and bring back a modem that is missing now
#   bash after-sleep.sh undo   remove the rule
#
# When the FM350-GL restarts, its driver makes the control ports again but keeps the network
# port wwan0. By then ModemManager has put wwan0 on its list of ignored ports, never takes it
# off again, and says "Failed to find a net port in the MBIM modem". Announcing wwan0 again
# doesn't help. The rule restarts ModemManager when the control port comes back, so it looks
# at all ports afresh. At boot the rule does nothing: ModemManager is not running yet.
set -euo pipefail

RULE=/etc/udev/rules.d/91-modem-after-sleep.rules
PORT=/dev/wwan0mbim0

die() { echo "STOP: $*" >&2; exit 1; }

modem() { [[ "$(mmcli -L 2>/dev/null)" == */Modem/* ]]; }

[ "$(id -u)" -ne 0 ] || die "Run this without sudo. It asks for your password itself."
case "${1:-}" in
"")
    sudo tee "$RULE" >/dev/null <<'RULES'
# Start ModemManager again when the modem's control port comes back. Made by after-sleep.sh.
ACTION=="add", SUBSYSTEM=="wwan", KERNEL=="wwan0mbim0", RUN+="/usr/bin/systemctl --no-block try-restart ModemManager.service"
RULES
    sudo udevadm control --reload
    if modem; then
        echo "Done. The modem is there now, and it will also come back after it restarts."
        exit 0
    fi
    [ -e "$PORT" ] || die "The rule is in, but the modem has no control port now. Reboot to get it back."
    echo "The modem is missing. Starting ModemManager again..."
    sudo systemctl restart ModemManager.service
    for _ in $(seq 30); do
        if modem; then
            echo "Done. The modem is back: $(mmcli -L | sed 's/^ *//')"
            exit 0
        fi
        sleep 1
    done
    die "The modem did not come back. Log: journalctl -u ModemManager -n 30"
    ;;
undo)
    sudo rm -f "$RULE"
    sudo udevadm control --reload
    echo "Done. The rule is removed."
    ;;
*) die "Use: bash $0 [undo]" ;;
esac
