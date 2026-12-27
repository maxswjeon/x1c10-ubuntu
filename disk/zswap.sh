#!/usr/bin/env bash
# zswap (compressed cache in RAM) in front of a 16 GB swap file,
# instead of the zram swap from zram.sh.
#
#   bash zswap.sh apply   remove zram, grow /swap.img to 16 GB, turn on zswap
#   bash zswap.sh undo    go back to zram (runs zram.sh apply)
#   bash zswap.sh status  show swap, compression ratio and settings
#
# If you use luks-optimize.sh, run "apply" after it is done and you rebooted.
# It checks this itself. No reboot needed afterwards.
set -euo pipefail

SWAP=/swap.img
SIZE_GIB=16
TMPFILES=/etc/tmpfiles.d/zswap.conf
SYSCTL=/etc/sysctl.d/99-zswap.conf
FSTAB=/etc/fstab
P=/sys/module/zswap/parameters
ZRAM_SCRIPT=$(cd "$(dirname "$0")" && pwd)/zram.sh

die() { echo "STOP: $*" >&2; exit 1; }
trap 'echo "STOP: line $LINENO failed: $BASH_COMMAND" >&2' ERR

[ "$(id -u)" -ne 0 ] || die "Run this without sudo. It asks for your password itself."

swap_file_on() { grep -q "^$SWAP " /proc/swaps; }
zram_on()      { grep -q '^/dev/zram0 ' /proc/swaps || [ -e /etc/systemd/zram-generator.conf ]; }

status() {
    echo; swapon --show
    echo; echo "zswap on: $(cat $P/enabled), algorithm: $(cat $P/compressor), RAM limit: $(cat $P/max_pool_percent)%"
    sysctl vm.swappiness
    awk '/^Zswap:/ { ram = $2 } /^Zswapped:/ { data = $2 }
         END { printf "zswap holds %.0f MiB in %.0f MiB of RAM", data/1024, ram/1024
               if (ram > 0 && data > 102400) printf ", ratio %.2f", data/ram
               print "" }' /proc/meminfo
    awk '$1 == "zswpwb" { printf "moved from zswap to disk since boot: %.0f MiB\n", $2*4/1024 }' /proc/vmstat
}

# Swap writes go straight to the disk, so stay away from a disk that is
# being re-encrypted, or whose layers don't agree on the sector size yet.
check_disk() {
    if pgrep -x cryptsetup >/dev/null || compgen -G '/dev/mapper/*-hotzone-*' >/dev/null; then
        die "The disk is still being re-encrypted. Wait for luks-optimize.sh, reboot, then run this again."
    fi
    lsblk -nsro TYPE,LOG-SEC "$(findmnt -no SOURCE /)" | awk '
        NR == 1 { top = $2 }
        $1 == "crypt" && $2 > top { bad = 1 }
        END { exit bad }' \
        || die "The disk was re-encrypted but not rebooted yet. Reboot, then run this again."
}

apply() {
    check_disk
    [ -d "$P" ] || die "This kernel has no zswap."
    [ -r "$ZRAM_SCRIPT" ] || die "zram.sh must be next to this script."
    grep -qE '^(#zram# )?/swap\.img[[:space:]]' "$FSTAB" || die "/swap.img is not in $FSTAB."
    [ "$(df --output=avail -BG / | tail -1 | tr -dc 0-9)" -gt $((SIZE_GIB + 10)) ] || die "Not enough free disk space."

    # Every page in zswap also reserves a place in the swap file, so the file
    # size is the limit for all swapped data.
    if [ "$(stat -c %s "$SWAP" 2>/dev/null || echo 0)" -ne $((SIZE_GIB * 1024 ** 3)) ]; then
        sudo rm -f "$SWAP.new"
        sudo install -m 600 /dev/null "$SWAP.new"
        sudo fallocate -l "${SIZE_GIB}G" "$SWAP.new"
        sudo mkswap "$SWAP.new"
        if swap_file_on; then sudo swapoff "$SWAP"; fi
        sudo mv -f "$SWAP.new" "$SWAP"
    fi

    # Set at every boot from here and not on the kernel command line: zstd is
    # a module, so it isn't there yet when the kernel reads its command line.
    sudo tee "$TMPFILES" >/dev/null <<'EOF'
# Written by zswap.sh
w /sys/module/zswap/parameters/compressor - - - - zstd
w /sys/module/zswap/parameters/enabled - - - - Y
EOF
    sudo systemd-tmpfiles --create "$TMPFILES"

    # zswap is on already, so anything in zram moves over compressed.
    # This turns the swap file on before it turns zram off.
    if zram_on; then bash "$ZRAM_SCRIPT" undo; fi
    swap_file_on || sudo swapon "$SWAP"

    sudo tee "$SYSCTL" >/dev/null <<'EOF'
# Written by zswap.sh. Most swap stays in RAM, so treat swapping as no more
# expensive than reading files again (Ubuntu's default is 60).
vm.swappiness = 100
EOF
    sudo sysctl -q -p "$SYSCTL"

    status
    swap_file_on                          || die "/swap.img is not on."
    [ "$(cat $P/enabled)" = Y ]           || die "zswap did not turn on."
    [ "$(cat $P/compressor)" = zstd ]     || die "zswap is not using zstd."
    ! grep -q '^/dev/zram0 ' /proc/swaps  || die "zram is still on."
    echo; echo "Done."
}

undo() {
    [ -r "$ZRAM_SCRIPT" ] || die "zram.sh must be next to this script."
    sudo rm -f "$TMPFILES" "$SYSCTL"
    echo N   | sudo tee "$P/enabled" >/dev/null
    echo lzo | sudo tee "$P/compressor" >/dev/null
    bash "$ZRAM_SCRIPT" apply
    echo "zswap is off, zram is back. /swap.img stays at its new size, switched off."
}

case "${1:-}" in
    apply)  apply ;;
    undo)   undo ;;
    status) status ;;
    *) die "Use: bash $0 apply | undo | status" ;;
esac
