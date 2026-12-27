#!/usr/bin/env bash
# Driver for the infrared (IR) camera, needed for face login.
#
#   bash ir-camera-driver.sh install   build and install the driver, then reboot
#   bash ir-camera-driver.sh test      after the reboot: record 1.5 s with the IR light on
#   bash ir-camera-driver.sh undo      go back to Ubuntu's own camera modules
#
# The driver is unofficial (github.com/eunwoo1104/x1c11-ir-camera, the
# submodule in ../ir-camera) and was made for the X1 Carbon Gen 11. It replaces two
# of Ubuntu's camera modules with patched copies. Login and sudo don't change.
set -euo pipefail

SRC="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)/ir-camera"
KVER=$(uname -r)
MODDIR=/lib/modules/$KVER/updates/dkms
DRACUT=/etc/dracut.conf.d/90-x1c11-no-ipu6.conf
MOK=/var/lib/shim-signed/mok/MOK.der

die() { echo "STOP: $*" >&2; exit 1; }

# Whole outputs are read before searching: "| grep -q" can misreport under pipefail.
check_boot_image() { # The disk must still unlock at boot, with the TPM if it is set up.
    local image="/boot/initrd.img-$KVER" files tab
    files=$(sudo lsinitrd "$image") || return 1
    tab=$(sudo lsinitrd -f etc/crypttab "$image") || return 1
    grep -q '^dm_crypt-0' <<<"$tab" || return 1
    if grep -q 'tpm2-device=' /etc/crypttab; then
        grep -q 'tpm2-device=' <<<"$tab" || return 1
        grep -q 'libcryptsetup-token-systemd-tpm2' <<<"$files" || return 1
        grep -q 'libtss2-tcti-device' <<<"$files" || return 1
    fi
}

remove_driver() {
    if command -v dkms >/dev/null; then sudo "$SRC/tools/dkms-install.sh" remove; fi
    sudo rm -f "$DRACUT"
    sudo update-initramfs -u -k "$KVER"
    check_boot_image || die "The boot image looks wrong. Don't reboot before you fixed it. See the output above."
}

undo_failed_install() {
    trap - ERR
    echo
    echo "Something failed. Putting Ubuntu's own camera modules back."
    remove_driver
    die "The driver was not installed. See the output above."
}

enroll_key() { # Secure Boot only loads modules signed with a key you approve once.
    local state i
    if [ ! -e "$MOK" ]; then
        sudo env SHIM_NOTRIGGER=y update-secureboot-policy --new-key >/dev/null 2>&1 || true
        [ -e "$MOK" ] || die "Could not create the signing key. Nothing was installed."
    fi
    state=$(sudo mokutil --test-key "$MOK" 2>&1 || true)
    grep -q 'is not enrolled' <<<"$state" || { echo "Signing key: $state"; return 0; }
    echo
    echo "Choose a one-time password for the signing key (8 or more digits)."
    echo "You type it once more on a blue screen at the next boot."
    for i in 1 2 3; do
        if sudo mokutil --import "$MOK"; then
            sudo mokutil --timeout -1 >/dev/null 2>&1 || true   # the blue screen waits for you
            return 0
        fi
        echo "That did not work. Try again ($i of 3)."
    done
    die "The key was not registered. Nothing was installed."
}

[ "$(id -u)" -ne 0 ] || die "Run this without sudo. It asks for your password itself."
[ -d "$SRC/dkms" ] || die "$SRC is empty. Run: git submodule update --init"

case "${1:-}" in
install)
    [ -e /sys/bus/i2c/devices/i2c-OVTI9234:00 ] || die "This laptop has no OV9234 IR camera."
    [ -d "$SRC/dkms/src/${KVER%-*}" ] || die "The driver has no source for kernel $KVER yet. See ir-camera/tools/kernel-upgrade.sh."

    sudo apt-get install -y dkms gcc make v4l-utils i2c-tools bc
    echo
    echo "Test build, as you and not as root:"
    MAKEFLAGS=-j$(nproc) bash "$SRC/tools/verify-build.sh" "$KVER" || die "The test build failed. Nothing was installed."
    rm -rf "$SRC/build"

    enroll_key

    trap undo_failed_install ERR
    # Keeps the camera modules out of the boot image, where they start without firmware.
    sudo install -D -o root -g root -m 0644 "$SRC/system/dracut/90-x1c11-no-ipu6.conf" "$DRACUT"
    if [ -n "$(sudo dkms status x1c11-ir-camera)" ]; then
        sudo "$SRC/tools/dkms-install.sh" reinstall
    else
        sudo "$SRC/tools/dkms-install.sh" install --no-hold-kernel
    fi
    for m in ov9234 ipu-bridge intel-ipu6-isys; do
        file=$(modinfo -k "$KVER" -F filename "$m")
        [[ $file == "$MODDIR"/* ]]
        signer=$(modinfo -k "$KVER" -F signer "$m")
        [ -n "$signer" ]
        echo "OK  $m  signed by: $signer"
    done
    sudo update-initramfs -u -k "$KVER"
    check_boot_image
    trap - ERR

    echo
    echo "Installed. Now reboot. On the blue screen (MOK management):"
    echo "  Enroll MOK > Continue > Yes > the one-time password > Reboot"
    echo "Don't skip it: without the key, the normal camera stops working too."
    echo "Then run: bash $0 test"
    ;;

test)
    command -v v4l2-ctl >/dev/null || die "Run 'install' first."
    bash "$SRC/tools/post-reboot-check.sh"
    echo
    if [ ! -e /sys/bus/i2c/devices/i2c-OVTI9234:00/driver ]; then
        die "The IR camera did not start. See the output above."
    fi
    echo "Open the camera shutter and look at the camera. Recording 1.5 seconds."
    sudo "$SRC/tools/ir-capture-test.sh" --led
    echo
    echo "The pictures stay on this laptop, in $SRC/captures."
    ;;

undo)
    remove_driver
    echo "Done. Reboot to load Ubuntu's own camera modules."
    ;;

*) die "Use: bash $0 install | test | undo" ;;
esac
