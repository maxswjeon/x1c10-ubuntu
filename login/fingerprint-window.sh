#!/usr/bin/env bash
# Use a fingerprint in the system's "Authentication Required" window (polkit).
# 1Password uses that window to unlock.
#
#   bash fingerprint-window.sh fingerprint   fingerprint, then password
#   bash fingerprint-window.sh undo          password only, as before
#
# Every app that uses this window accepts your finger too. sudo and the login
# screen don't change. Your password always keeps working. For the face, run
# "ir-face.sh window" afterwards.
set -euo pipefail

VENDOR=/usr/lib/pam.d/polkit-1
LOCAL=/etc/pam.d/polkit-1
MARK="# Made by 7-1password-unlock.sh"   # the script's first name: files changed by it are still recognized
FINGER_LINE="-auth   sufficient    pam_fprintd.so max-tries=3 timeout=10"
FACE_MARK="# Added by 10-ir-face.sh"         # from ir-face.sh

die() { echo "STOP: $*" >&2; exit 1; }

[ "$(id -u)" -ne 0 ] || die "Run this without sudo. It asks for your password itself."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

check_ours() { # never overwrite a polkit file that something else made
    [ ! -e "$LOCAL" ] || grep -qxF "$MARK" "$LOCAL" || die "$LOCAL exists and is not from this script."
}

has_face() { [ -e "$LOCAL" ] && grep -qxF "$FACE_MARK" "$LOCAL"; }

write_polkit() { # $@ = PAM lines to try before the password, in order
    printf '%s\n' "$@" >"$tmp/lines"
    awk -v mark="$MARK" -v lines="$tmp/lines" '
        NR == 1 { print; print mark; next }
        /^@include common-auth/ && !done { while ((getline l < lines) > 0) print l; done = 1 }
        { print }
        END { exit !done }
    ' "$VENDOR" >"$tmp/polkit-1" || die "$VENDOR has an unexpected layout. Nothing was changed."
    sudo install -o root -g root -m 0644 "$tmp/polkit-1" "$LOCAL"
}

try_it() { # $1 = what to do in the window. Puts the old setup back if it fails.
    echo
    echo "Test: a window will open. $1"
    if pkexec /usr/bin/true; then return 0; fi
    if [ -e "$tmp/before" ]; then
        sudo install -o root -g root -m 0644 "$tmp/before" "$LOCAL"
    else
        sudo rm -f "$LOCAL"
    fi
    die "The test did not pass, so the previous setup is back."
}

save_before() { [ ! -e "$LOCAL" ] || cp "$LOCAL" "$tmp/before"; }

case "${1:-}" in
fingerprint)
    check_ours
    ! has_face || die "This window already accepts your face or a finger. For the finger only: bash ir-face.sh off"
    fingers=$(fprintd-list "$USER" 2>/dev/null || true)
    grep -q ' - #' <<<"$fingers" || die "No fingerprint is enrolled. Add one in Settings > System > Users."
    save_before
    write_polkit "$FINGER_LINE"
    try_it "Touch the fingerprint reader. Don't type your password."
    echo "Done. Lock 1Password and unlock it with your finger."
    ;;

undo)
    check_ours
    ! has_face || die "Turn the face off first: bash ir-face.sh off"
    sudo rm -f "$LOCAL"
    echo "Done. The window asks for your password again."
    ;;

*) die "Use: bash $0 fingerprint | undo" ;;
esac
