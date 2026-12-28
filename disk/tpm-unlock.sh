#!/usr/bin/env bash
# Let the TPM chip help unlock the disk at boot. If you also want
# luks-optimize.sh, run that first.
#
#   bash tpm-unlock.sh pin      short PIN instead of the long passphrase (safer)
#   bash tpm-unlock.sh auto     no typing at boot (weaker if the laptop is stolen)
#   bash tpm-unlock.sh remove   go back to the passphrase only
#
# Your passphrase stays valid in every mode, but with a PIN systemd's question takes only
# the PIN. Run disk-prompt.sh install afterwards to type either one. If a firmware or Secure
# Boot update makes the TPM refuse, enter the passphrase and run this script again.
set -euo pipefail

# The LUKS partition under the root file system, found through its layers.
layers=$(lsblk -nspro NAME,TYPE "$(findmnt -no SOURCE /)")
MAP=$(awk '$2 == "crypt" { sub(".*/", "", $1); print $1 }' <<<"$layers")
PART=$(awk '$2 == "crypt" { below = 1 } below && $2 == "part" { print $1 }' <<<"$layers")
MODE=${1:-}

die() { echo "STOP: $*" >&2; exit 1; }

[ "$(id -u)" -ne 0 ] || die "Run this without sudo. It asks for your password itself."
case "$MODE" in pin|auto|remove) ;; *) die "Use: bash $0 pin | auto | remove" ;; esac
[[ -n "$MAP" && -b "$PART" && "$MAP" != *$'\n'* ]] || die "The root file system is not on exactly one LUKS partition."
sudo -v
[ "$(sudo awk -v m="$MAP" '$1 == m' /etc/crypttab | wc -l)" = 1 ] || die "No single $MAP line in /etc/crypttab."
# Read whole outputs before searching: "| grep -q" can misreport under pipefail.
dump=$(sudo cryptsetup luksDump "$PART")
if grep -qi reencrypt <<<"$dump"; then die "The disk is being re-encrypted. Finish luks-optimize.sh first."; fi

saved="/etc/crypttab.before-tpm-$(date +%Y%m%d-%H%M%S)"
sudo cp -a /etc/crypttab "$saved"

set_crypttab() { # $1 = yes or no: use the TPM
    sudo sed -i -E "/^${MAP}[[:space:]]/ s/,tpm2-device=auto//" /etc/crypttab
    [ "$1" = no ] || sudo sed -i -E "/^${MAP}[[:space:]]/ s/[[:space:]]*\$/,tpm2-device=auto/" /etc/crypttab
}

undo() {
    echo "Something failed. Restoring /etc/crypttab and the boot image."
    sudo cp -a "$saved" /etc/crypttab
    sudo update-initramfs -u -k all
}

if [ "$MODE" = remove ]; then
    set_crypttab no
    sudo update-initramfs -u -k all
    sudo systemd-cryptenroll --wipe-slot=tpm2 "$PART"
    echo "Done. The next boot asks for your passphrase."
    exit 0
fi

command -v tpm2 >/dev/null || die "tpm2-tools is missing. Install it with: sudo apt install tpm2-tools"

pin=no; [ "$MODE" = auto ] || pin=yes
echo "Enter your DISK passphrase when asked$([ "$pin" = no ] || echo ", then choose a new PIN")."
sudo systemd-cryptenroll --wipe-slot=tpm2 --tpm2-device=auto --tpm2-pcrs=7 \
    --tpm2-with-pin="$pin" "$PART"

trap undo ERR
set_crypttab yes
sudo update-initramfs -u -k all

# Make sure the boot image can really use the TPM before you reboot.
image="/boot/initrd.img-$(uname -r)"
files=$(sudo lsinitrd "$image")
grep -q 'libcryptsetup-token-systemd-tpm2' <<<"$files"
grep -q 'libtss2-tcti-device' <<<"$files"
tab=$(sudo lsinitrd -f etc/crypttab "$image")
grep -q 'tpm2-device=auto' <<<"$tab"
trap - ERR

echo "Done. Boot image checked. Reboot to try it."
[ "$pin" = no ] || echo "To type the PIN or the passphrase at the same question: bash disk-prompt.sh install"
