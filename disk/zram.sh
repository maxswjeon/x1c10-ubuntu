#!/usr/bin/env bash
# Compressed swap in RAM (zram) instead of the 8 GB swap file.
#
#   bash zram.sh apply   install and turn on zram, turn off /swap.img
#   bash zram.sh undo    go back to /swap.img and Ubuntu's default settings
#   bash zram.sh status  show size, compression ratio and settings
#
# /swap.img is only switched off, not deleted, so "undo" can bring it back.
# No reboot needed. Settings stay after a reboot.
set -euo pipefail

CONF=/etc/systemd/zram-generator.conf
SYSCTL=/etc/sysctl.d/99-zram.conf
FSTAB=/etc/fstab
MARK='#zram# '     # put in front of the swap file's line in fstab

die() { echo "STOP: $*" >&2; exit 1; }
trap 'echo "STOP: line $LINENO failed: $BASH_COMMAND" >&2' ERR

[ "$(id -u)" -ne 0 ] || die "Run this without sudo. It asks for your password itself."

status() {
    echo; swapon --show
    echo; sysctl vm.swappiness vm.page-cluster vm.watermark_boost_factor vm.watermark_scale_factor
    if [ -r /sys/block/zram0/mm_stat ]; then
        echo; echo "zram algorithm: $(cat /sys/block/zram0/comp_algorithm)"
        awk '{ printf "data %.0f MiB, real RAM %.0f MiB", $1/1048576, $3/1048576
               if ($3 > 0 && $1 > 104857600) printf ", ratio %.2f", $1/$3
               print "" }' /sys/block/zram0/mm_stat
    fi
}

apply() {
    # zswap in front of zram would compress everything twice.
    [ "$(cat /sys/module/zswap/parameters/enabled)" = N ] || die "zswap is on. Turn it off first."

    sudo apt-get install -y systemd-zram-generator

    sudo tee "$CONF" >/dev/null <<'EOF'
# Written by zram.sh
[zram0]
# 16 GiB, half of the RAM in a 32 GB laptop. RAM is only used as pages are swapped out.
zram-size = 16384
compression-algorithm = zstd
swap-priority = 100
EOF

    sudo tee "$SYSCTL" >/dev/null <<'EOF'
# Written by zram.sh. Swap is in RAM, so using it is cheaper than the disk.
vm.swappiness = 180
# Read one page at a time: reading neighbours ahead has no benefit in RAM.
vm.page-cluster = 0
# Start freeing memory a little earlier, in the background.
vm.watermark_boost_factor = 0
vm.watermark_scale_factor = 125
EOF

    sudo modprobe zram
    sudo systemctl daemon-reload
    # restart, so a device made with the package's default size is rebuilt
    sudo systemctl restart systemd-zram-setup@zram0.service
    sudo systemctl start dev-zram0.swap
    grep -q '^/dev/zram0 ' /proc/swaps || die "zram did not start. /swap.img is still on, nothing is lost."
    sudo sysctl -q -p "$SYSCTL"

    # Only now, with zram working, switch the swap file off.
    if grep -qE '^/swap\.img[[:space:]]' "$FSTAB"; then
        sudo cp -a "$FSTAB" "$FSTAB.before-zram"
        sudo sed -i -E "s|^(/swap\.img[[:space:]])|${MARK}\1|" "$FSTAB"
    fi
    if grep -q '^/swap.img ' /proc/swaps; then sudo swapoff /swap.img; fi
    sudo systemctl daemon-reload

    status
    echo; echo "Done."
}

undo() {
    # Swap file first, so there is always some swap.
    sudo sed -i "s|^${MARK}||" "$FSTAB"
    sudo systemctl daemon-reload
    grep -q '^/swap.img ' /proc/swaps || sudo swapon /swap.img
    if grep -q '^/dev/zram0 ' /proc/swaps; then sudo systemctl stop dev-zram0.swap; fi
    sudo systemctl stop systemd-zram-setup@zram0.service
    sudo rm -f "$CONF" "$SYSCTL"
    sudo apt-get purge -y systemd-zram-generator
    sudo sysctl -q vm.swappiness=60 vm.page-cluster=3 vm.watermark_boost_factor=15000 vm.watermark_scale_factor=10
    status
    echo; echo "Undone. /swap.img is back."
}

case "${1:-}" in
    apply)  apply ;;
    undo)   undo ;;
    status) status ;;
    *) die "Use: bash $0 apply | undo | status" ;;
esac
