#!/usr/bin/env bash
# Use a fingerprint for sudo, and optionally your face.
#
#   bash sudo.sh fingerprint   fingerprint, then password
#   bash sudo.sh face          face (then Enter) or fingerprint, whichever comes
#                              first. Ctrl+C skips to the password.
#                              (needs "ir-face.sh setup" first)
#   bash sudo.sh undo          password only, as before
#
# Changes only /etc/pam.d/sudo and /etc/pam.d/sudo-i. Your password always works.
# The change is tested right away. If the test fails, the old files come back.
set -euo pipefail

FILES=(/etc/pam.d/sudo /etc/pam.d/sudo-i)
MARK="# Added by 8-sudo-unlock.sh"   # the script's first name: files changed by it are still recognized
FINGER_LINE="-auth   sufficient    pam_fprintd.so max-tries=3 timeout=10"
HELPER=/usr/local/libexec/x1c11-ir/face-or-finger
FACE_LINE="-auth   sufficient    pam_exec.so quiet quiet_log seteuid $HELPER"

die() { echo "STOP: $*" >&2; exit 1; }

edit() { # $1 = PAM file, the rest = lines to try before the password. Prints the result.
    local file=$1; shift
    LINES_TO_ADD=$(printf '%s\n' "$@") awk -v mark="$MARK" -v finger="$FINGER_LINE" -v face="$FACE_LINE" '
        $0 == mark || $0 == finger || $0 == face { next }
        /^@include common-auth/ && !done {
            if (ENVIRON["LINES_TO_ADD"] != "") { print mark; print ENVIRON["LINES_TO_ADD"] }
            done = 1
        }
        { print }
        END { exit !done }
    ' "$file"
}

# ---- Runs as root in one process, so it can put the files back even if sudo breaks.
if [ "${1:-}" = --as-root ]; then
    [ "$(id -u)" -eq 0 ] || die "This part is started by the script itself."
    mode=$2 user=$3
    case "$mode" in
        fingerprint) add=("$FINGER_LINE") hint="Touch the fingerprint reader." ;;
        face)        add=("$FACE_LINE") hint="Look at the camera and press Enter, or touch the fingerprint reader."
                     install -D -o root -g root -m 0755 "${0%/*}/face-or-finger.py" "$HELPER"
                     [ -e "${HELPER%/*}/face-check" ] ||
                         install -o root -g root -m 0755 "${0%/*}/ir-face/face-check" "${HELPER%/*}/face-check" ;;
        undo)        add=() ;;
        *)           die "Unknown mode: $mode" ;;
    esac

    tmp=$(mktemp -d)
    changed=no
    finish() {
        if [ "$changed" = yes ]; then
            for f in "${FILES[@]}"; do cp -p "$tmp/${f##*/}.old" "$f"; done
            echo "The test did not pass, so the old files are back. sudo works as before." >&2
        fi
        rm -rf "$tmp"
    }
    trap finish EXIT
    trap 'exit 1' INT TERM HUP

    for f in "${FILES[@]}"; do
        cp -p "$f" "$tmp/${f##*/}.old"
        edit "$f" "${add[@]}" >"$tmp/${f##*/}.new" || die "$f has an unexpected layout. Nothing was changed."
    done
    changed=yes
    # "cat >" keeps the owner and permissions of the existing file.
    for f in "${FILES[@]}"; do cat "$tmp/${f##*/}.new" >"$f"; done

    if [ "$mode" != undo ]; then
        echo
        echo "Test: $hint Don't type your password."
        runuser -u "$user" -- sudo -k
        # No keyboard input here, so a password can't pass this test by accident.
        timeout --foreground -k 3 45 runuser -u "$user" -- sudo -S -v </dev/null
    fi
    changed=no
    exit 0
fi

# ---- Runs as you.
[ "$(id -u)" -ne 0 ] || die "Run this without sudo. It asks for your password itself."
mode=${1:-}
case "$mode" in
    fingerprint|face)
        fingers=$(fprintd-list "$USER" 2>/dev/null || true)
        grep -q ' - #' <<<"$fingers" || die "No fingerprint is enrolled. Add one in Settings > System > Users."
        ;;
    undo) ;;
    *) die "Use: bash $0 fingerprint | face | undo" ;;
esac
if [ "$mode" = face ]; then
    [ -f "$(dirname "$(readlink -f "$0")")/face-or-finger.py" ] || die "face-or-finger.py is missing next to this script."
    command -v x1c11-face >/dev/null || die "The face service is not installed. Run ir-face.sh setup first."
    faces=$(x1c11-face list) || die "The face service does not answer: journalctl -u x1c11-face-authd -n 20"
    [ "$faces" != "OK 0 samples" ] || die "No face is enrolled. Run ir-face.sh enroll first."
fi

sudo bash "$(readlink -f "$0")" --as-root "$mode" "$USER"
case "$mode" in
    undo) echo "Done. sudo asks for your password only." ;;
    *)    echo "Done. Try it in a new terminal: sudo -k; sudo true" ;;
esac
