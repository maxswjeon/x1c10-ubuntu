#!/usr/bin/env bash
# Add the missing GPS port to the 5G modem's driver. This is an experiment.
#
#   bash gps.sh build     only build and check the driver, change nothing
#   bash gps.sh install   build it, sign it and install it. Reboot afterwards
#   bash gps.sh check     after the reboot: is the GPS port there, does 5G work?
#   bash gps.sh undo      go back to Ubuntu's own driver. Reboot afterwards
#
# The driver is Ubuntu's own source (gps/src/) plus gps/gnss-port.patch,
# which only adds the port. Ubuntu's driver file stays where it is: the new one is
# used first because it is in the "updates" folder. After a kernel update, Ubuntu's
# driver is used again until this script is run for the new kernel.
set -euo pipefail

HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
SRC="$HERE/gps"
KVER=$(uname -r)
HEADERS=/lib/modules/$KVER/build
STOCK=/lib/modules/$KVER/kernel/drivers/net/wwan/t7xx/mtk_t7xx.ko.zst
NEW=/lib/modules/$KVER/updates/mtk_t7xx.ko
MOK=/var/lib/shim-signed/mok/MOK

die() { echo "STOP: $*" >&2; exit 1; }

build() { # Leaves the driver in $work/mtk_t7xx.ko
    local abi=${KVER%-generic}
    [ -d "$SRC/src/$abi" ] || die "There is no driver source for kernel $KVER yet. Add it to $SRC/src/$abi (see gps/README.md)."
    [ -e "$HEADERS/Makefile" ] || die "Kernel headers are missing: sudo apt install linux-headers-$KVER"
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    cp -r "$SRC/src/$abi/." "$work"
    patch -s -p1 -d "$work" <"$SRC/gnss-port.patch" || die "The patch does not fit this kernel's driver."
    echo "Building the driver for $KVER..."
    make -s -j"$(nproc)" -C "$HEADERS" M="$work" modules >"$work/build.log" 2>&1 ||
        { tail -n 30 "$work/build.log" >&2; die "The build failed."; }
    strip --strip-debug "$work/mtk_t7xx.ko"

    # The new driver must need exactly the same kernel functions as Ubuntu's.
    zstd -dqc "$STOCK" >"$work/stock.ko"
    cmp -s <(modprobe --dump-modversions "$work/stock.ko" | sort) \
           <(modprobe --dump-modversions "$work/mtk_t7xx.ko" | sort) ||
        die "The new driver does not match Ubuntu's kernel interface."
    [ "$(modinfo -F vermagic "$work/mtk_t7xx.ko")" = "$(modinfo -F vermagic "$work/stock.ko")" ] ||
        die "The new driver is for another kernel version."
    [[ "$(strings "$work/mtk_t7xx.ko")" == *t7xx_ap_gnss* ]] || die "The GPS port is not in the new driver."
    echo "Built and checked. It fits this kernel."
}

remove() {
    sudo rm -f "$NEW"
    sudo depmod "$KVER"
}

[ "$(id -u)" -ne 0 ] || die "Run this without sudo. It asks for your password itself."
case "${1:-}" in
    build) build ;;
    install)
        build
        state=$(mokutil --test-key "$MOK.der" 2>&1 || true)
        [[ "$state" == *"is already enrolled"* ]] ||
            die "The signing key is not approved, so Secure Boot would refuse the driver. login/ir-camera-driver.sh install sets it up."
        sudo "$HEADERS/scripts/sign-file" sha256 "$MOK.priv" "$MOK.der" "$work/mtk_t7xx.ko"
        [ -n "$(modinfo -F signer "$work/mtk_t7xx.ko")" ] || die "Signing failed. Nothing was installed."
        sudo install -D -o root -g root -m 644 "$work/mtk_t7xx.ko" "$NEW"
        sudo depmod "$KVER"
        if [ "$(modinfo -n mtk_t7xx)" != "$NEW" ]; then
            remove
            die "The system would not use the new driver, so it was removed again."
        fi
        echo
        echo "Installed. Reboot, then run:  bash $0 check"
        echo "If 5G does not work after the reboot:  bash $0 undo   and reboot again."
        ;;
    check)
        [ -e "$NEW" ] || die "The new driver is not installed for kernel $KVER."
        if [ "$(cat /sys/module/mtk_t7xx/srcversion 2>/dev/null)" = "$(modinfo -F srcversion "$NEW")" ]; then
            echo "Driver:   the new one is running"
        else
            echo "Driver:   the new one is NOT running (reboot first)"
        fi
        gnss=(/dev/gnss*)
        if [ -e "${gnss[0]}" ]; then echo "GPS port: ${gnss[*]}"; else echo "GPS port: missing"; fi
        state=$(mmcli -m any --output-keyvalue 2>/dev/null || true)
        state=$(awk -F' *: *' '$1 == "modem.generic.state" { print $2 }' <<<"$state")
        echo "5G modem: ${state:-not found}   (registered or connected = working)"
        echo "Driver messages since the last boot:"
        journalctl -k -b --no-pager -q -o cat | grep -E "mtk_t7xx|gnss" | tail -n 15 | sed 's/^/  /' || true
        echo
        echo "To try GPS, go to a window or outside:  bash ${HERE%/*}/sensors/sensor-check.sh gps"
        ;;
    undo)
        remove
        echo "Ubuntu's own driver is back: $(modinfo -n mtk_t7xx)"
        echo "Reboot to use it."
        ;;
    *) die "Use: bash $0 build | install | check | undo" ;;
esac
