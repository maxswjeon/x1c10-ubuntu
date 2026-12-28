#!/usr/bin/env bash
# Face or fingerprint at the login screen after a boot, and an open GNOME keyring after it.
# Run gaze-ir.sh use (or ir-face.sh lock) and enroll a fingerprint first.
#
#   bash login-screen.sh install    turn it on. Asks for your login password once
#   bash login-screen.sh password   run this after you change your login password
#   bash login-screen.sh undo       turn it off and delete the stored password
#
# The keyring opens only with your login password, and a face or a finger doesn't give
# one. So this stores the password encrypted: it can be read only on this laptop, with
# its TPM chip, by root. If it is missing or old, login still works and the keyring asks
# for its password as before. Typing your password at the login screen works as always.
set -euo pipefail

HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
HELPERS=/usr/local/libexec/x1c11-ir
BOTH=$HELPERS/face-or-finger
KEY=$HELPERS/keyring-key
STORE=/var/lib/login-screen
PAM=/etc/pam.d/gdm-fingerprint
MARK="# Added by login-screen.sh"

die() { echo "STOP: $*" >&2; exit 1; }

[ "$(id -u)" -ne 0 ] || die "Run this without sudo. It asks for your password itself."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

edit() { # $1 = on or off. Prints the new PAM file.
    # A match skips pam_fprintd. Anything else goes on to it, as without this script.
    awk -v mode="$1" -v mark="$MARK" \
        -v both="-auth   [success=1 default=ignore]  pam_exec.so quiet quiet_log stdout $BOTH" \
        -v seal="-auth   optional  pam_exec.so quiet quiet_log $KEY" \
        -v token="-auth   optional  pam_systemd_loadkey.so keyname=login-screen" '
        $0 == mark || $0 == both || $0 == seal || $0 == token { next }
        /^auth[ \t]+required[ \t]+pam_fprintd\.so[ \t]*$/ {
            if (mode == "on") { print mark; print both }
            print; finger++; next
        }
        /^auth[ \t]+optional[ \t]+pam_gnome_keyring\.so[ \t]*$/ && finger {
            if (mode == "on") { print mark; print seal; print token }
            keyring++
        }
        { print }
        END { exit !(finger == 1 && keyring == 1) }
    ' "$PAM"
}

apply() { # $1 = on or off
    edit "$1" >"$tmp/new" || die "$PAM has an unexpected layout. It was not changed."
    cmp -s "$tmp/new" "$PAM" || sudo install -o root -g root -m 0644 "$tmp/new" "$PAM"
}

store_password() {
    local password
    read -r -s -p "Login password of $USER (stored encrypted for the keyring): " password
    echo
    # Compare it with the system's own hash first: a wrong one would never open the keyring.
    printf '%s' "$password" | sudo perl -e '
        my $hash = (getpwnam($ARGV[0]))[1]; local $/; my $p = <STDIN>;
        exit((length($hash) > 9 && crypt($p, $hash) eq $hash) ? 0 : 1)' "$USER" ||
        die "That is not your login password. Nothing was stored."
    sudo install -d -o root -g root -m 0700 "$STORE"
    printf '%s' "$password" | sudo systemd-creds encrypt --with-key=host+tpm2 --tpm2-pcrs= --name=login-screen - "$STORE/new"
    # Read it back before it counts.
    [ "$(sudo systemd-creds decrypt --name=login-screen "$STORE/new" - | sha256sum)" = "$(printf '%s' "$password" | sha256sum)" ] ||
        die "The TPM did not give the password back. Nothing was changed."
    sudo chmod 0600 "$STORE/new"
    sudo mv "$STORE/new" "$STORE/$(id -u).cred"
}

case "${1:-}" in
install)
    [ -x "$HELPERS/face-check" ] || die "Set up the face first: ir-face.sh setup and lock, or gaze-ir.sh use."
    [ -e /usr/lib/x86_64-linux-gnu/security/pam_systemd_loadkey.so ] || die "pam_systemd_loadkey is missing."
    LC_ALL=C fprintd-list "$USER" 2>/dev/null | grep -q '#0' || die "No fingerprint is enrolled: Settings > System > Users."
    edit on >/dev/null || die "$PAM has an unexpected layout. Nothing was changed."
    command -v keyctl >/dev/null || sudo apt-get install -y keyutils
    store_password
    sudo install -o root -g root -m 0755 "$HERE/face-or-finger.py" "$BOTH"
    sudo install -o root -g root -m 0755 "$HERE/login-screen/keyring-key" "$KEY"
    apply on
    echo "Done. Try it: log out, pick your name, and look at the camera or use your finger."
    echo "After that, no app should ask for the keyring password."
    ;;
password)
    [ -x "$KEY" ] || die "Run 'install' first."
    store_password
    echo "Done. The new password opens the keyring from the next login on."
    ;;
undo)
    apply off
    sudo rm -rf /var/lib/login-screen
    sudo rm -f "$KEY"
    echo "Done. The login screen works as before, and the stored password is deleted."
    ;;
*) die "Use: bash $0 install | password | undo" ;;
esac
