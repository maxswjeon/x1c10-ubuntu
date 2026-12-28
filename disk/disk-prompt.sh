#!/usr/bin/env bash
# One question at boot that accepts the disk PIN or the disk passphrase.
#
#   bash disk-prompt.sh install   add it to the boot image. Reboot to try it
#   bash disk-prompt.sh undo      go back to systemd's own question
#
# With a TPM PIN (tpm-unlock.sh pin), systemd asks only for the PIN, again and again, and
# never takes the passphrase. This asks first and tries what you typed as both.
# If it ever fails, systemd's own PIN question comes up as before.
set -euo pipefail

HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
MODULE=/usr/lib/dracut/modules.d/72disk-prompt
IMAGE=/boot/initrd.img-$(uname -r)

die() { echo "STOP: $*" >&2; exit 1; }

undo() {
    sudo rm -rf /usr/lib/dracut/modules.d/72disk-prompt
    sudo update-initramfs -u -k all
}

[ "$(id -u)" -ne 0 ] || die "Run this without sudo. It asks for your password itself."
case "${1:-}" in
install)
    command -v lsinitrd >/dev/null || die "This boot image is not made by dracut."
    sudo grep -q 'tpm2-device=' /etc/crypttab || die "The disk does not use the TPM. Run tpm-unlock.sh pin first."
    sudo install -d -m 0755 "$MODULE"
    sudo install -o root -g root -m 0755 "$HERE/disk-prompt/disk-prompt" "$HERE/disk-prompt/module-setup.sh" "$MODULE/"
    sudo install -o root -g root -m 0644 "$HERE/disk-prompt/disk-prompt.conf" "$MODULE/"

    trap 'echo "Something failed. Making the old boot image again."; undo' ERR
    sudo update-initramfs -u -k all
    # Everything it needs has to be in the image, and what was there before too.
    files=$(sudo lsinitrd "$IMAGE")
    for f in usr/lib/disk-prompt 'systemd-cryptsetup@.service.d/disk-prompt.conf' usr/bin/systemd-ask-password \
             usr/bin/systemd-cryptsetup libcryptsetup-token-systemd-tpm2 libtss2-tcti-device; do
        grep -qF "$f" <<<"$files"
    done
    tab=$(sudo lsinitrd -f etc/crypttab "$IMAGE")
    grep -q 'tpm2-device=' <<<"$tab"
    trap - ERR
    echo "Done. Boot image checked. Reboot to try it: type the PIN or the passphrase."
    ;;
undo)
    undo
    echo "Done. The next boot asks for the PIN only, as before."
    ;;
*) die "Use: bash $0 install | undo" ;;
esac
