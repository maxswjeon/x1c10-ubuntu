#!/usr/bin/env bash
# Face login with the infrared (IR) camera. Run after ir-camera-driver.sh.
#
#   bash ir-face.sh setup    install the face service, enroll your face, test it
#   bash ir-face.sh enroll   add more samples (with glasses, other light)
#   bash ir-face.sh lock     unlock the lock screen with your face. It keeps trying for
#                            30 seconds and never blocks the password or fingerprint.
#   bash ir-face.sh window   accept your face in the system password window, which
#                            1Password uses. After a match you press Enter to confirm.
#   bash ir-face.sh off      stop using your face everywhere, keep the enrolled face
#   bash ir-face.sh remove   remove the service and the enrolled face
#
# Your password and fingerprint keep working. For sudo, see sudo.sh.
set -euo pipefail

HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
SRC="${HERE%/*}/ir-camera"
HELPER=/usr/local/libexec/x1c11-ir/face-pam
UNLOCK=/usr/local/libexec/x1c11-ir/face-unlock
UNIT=/etc/systemd/system/x1c11-face-unlock@.service
CONF=/etc/x1c11-ir.conf
GDM=/etc/pam.d/gdm-password
POLKIT=/etc/pam.d/polkit-1
MARK="# Added by 10-ir-face.sh"   # the script's first name: files changed by it are still recognized
FACE_LINE="-auth   sufficient    pam_exec.so quiet $HELPER"
# The password window: wait for the face or a finger, then ask for Enter after a face.
BOTH=/usr/local/libexec/x1c11-ir/face-or-finger
WINDOW_1="-auth   sufficient    pam_exec.so quiet quiet_log stdout seteuid $BOTH"
WINDOW_2="-auth   sufficient    pam_exec.so quiet quiet_log expose_authtok seteuid $BOTH --confirm"
FINGER_LINE="-auth   sufficient    pam_fprintd.so max-tries=3 timeout=10"   # from fingerprint-window.sh
EXT=face-confirm@local
EXT_DIR=$HOME/.local/share/gnome-shell/extensions/$EXT

die() { echo "STOP: $*" >&2; exit 1; }

[ "$(id -u)" -ne 0 ] || die "Run this without sudo. It asks for your password itself."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

edit() { # $1 = PAM file, $2 = on or off. Prints the new file.
    awk -v mark="$MARK" -v face="$FACE_LINE" -v mode="$2" '
        $0 == mark || $0 == face { next }
        !done && /^@include common-auth/ {
            if (mode == "on") { print mark; print face }
            done = 1
        }
        { print }
        END { exit !done }
    ' "$1"
}

edit_window() { # $1 = on or off. The same for the password window, where the finger moves too.
    awk -v mark="$MARK" -v w1="$WINDOW_1" -v w2="$WINDOW_2" -v finger="$FINGER_LINE" -v mode="$1" '
        $0 == mark || $0 == w1 || $0 == w2 || $0 == finger { next }
        !done && /^@include common-auth/ {
            if (mode == "on") { print mark; print w1; print w2 } else print finger
            done = 1
        }
        { print }
        END { exit !done }
    ' "$POLKIT"
}

apply() { # $1 = PAM file, $2 = on or off
    if [ "$1" = "$POLKIT" ]; then edit_window "$2"; else edit "$1" "$2"; fi >"$tmp/new" || die "$1 has an unexpected layout. It was not changed."
    cmp -s "$tmp/new" "$1" || sudo install -o root -g root -m 0644 "$tmp/new" "$1"
}

face_off() {
    [ ! -e "$GDM" ] || apply "$GDM" off
    [ ! -e "$POLKIT" ] || ! grep -qxF "$MARK" "$POLKIT" || apply "$POLKIT" off
    gnome-extensions disable "$EXT" 2>/dev/null || true
}

install_helpers() {
    cat >"$tmp/face-pam" <<'FILE'
#!/bin/sh
# Called by PAM. Made by login/ir-face.sh. Exit 0 = the face matched.
if [ "$PAM_SERVICE" = gdm-password ]; then
    # Lock screen: look for the face in the background and go straight on to the
    # password, so nothing waits. A new prompt starts the 30 seconds again.
    systemctl --no-block restart "x1c11-face-unlock@$(id -u "$PAM_USER").service"
    exit 1
fi
exec /usr/local/bin/x1c11-face
FILE
    cat >"$tmp/face-unlock" <<'FILE'
#!/bin/sh
# Started by face-pam. Made by login/ir-face.sh. $1 = user id.
# Looks for the user's face for 30 seconds and unlocks the user's locked session.
# Does nothing at the first login: there is no session yet, and the password is
# needed there to open the GNOME keyring.
user=$(id -nu "$1") || exit 1
prop() { loginctl show-session "$1" -p "$2" --value 2>/dev/null; }

session=
for s in $(loginctl show-user "$1" -p Sessions --value 2>/dev/null); do
    case "$(prop "$s" Type)" in
        wayland|x11) [ "$(prop "$s" Active)" != yes ] || session=$s ;;
    esac
done
[ -n "$session" ] || exit 0

end=$(($(date +%s) + 30))
while [ "$(date +%s)" -lt "$end" ]; do
    [ "$(prop "$session" LockedHint)" = yes ] || exit 0      # unlocked another way
    ! grep -qs closed /proc/acpi/button/lid/*/state || exit 0
    started=$(date +%s)
    if PAM_TYPE=auth PAM_USER="$user" PAM_SERVICE=lock-screen /usr/local/bin/x1c11-face; then
        [ "$(prop "$session" LockedHint)" != yes ] || loginctl unlock-session "$session"
        exit 0
    fi
    # A quick "no" means the camera was busy or not ready. Don't hammer it.
    [ $(($(date +%s) - started)) -ge 1 ] || sleep 1
done
FILE
    cat >"$tmp/unit" <<FILE
# Made by login/ir-face.sh
[Unit]
Description=Look for the face of user %i and unlock the screen
StartLimitIntervalSec=0

[Service]
Type=exec
ExecStart=$UNLOCK %i
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateNetwork=yes
RestrictAddressFamilies=AF_UNIX
FILE
    sudo install -o root -g root -m 0755 "$tmp/face-unlock" "$UNLOCK"
    sudo install -o root -g root -m 0644 "$tmp/unit" "$UNIT"
    sudo systemctl daemon-reload
    sudo install -o root -g root -m 0755 "$tmp/face-pam" "$HELPER"
}

tune() { # Only changes values that are still the defaults.
    # The owner's face scored 0.89 to 0.96 in tests, so 0.60 is stricter and still far away.
    # More light checks per try: the IR light sometimes answers late.
    if grep -qxE 'MATCH_THRESHOLD=0\.45|LV_TRIES=2' "$CONF"; then
        sudo sed -i 's/^MATCH_THRESHOLD=0\.45$/MATCH_THRESHOLD=0.60/; s/^LV_TRIES=2$/LV_TRIES=4/' "$CONF"
        sudo systemctl restart x1c11-face-authd.service
    fi
    local i
    for i in $(seq 20); do
        if x1c11-face list >/dev/null 2>&1; then return 0; fi
        sleep 1
    done
    die "The face service did not start: journalctl -u x1c11-face-authd -n 20"
}

need_face() {
    command -v x1c11-face >/dev/null && [ -x "$HELPER" ] || die "Run 'setup' first."
    local n
    n=$(x1c11-face list) || die "The face service does not answer: journalctl -u x1c11-face-authd -n 20"
    [ "$n" != "OK 0 samples" ] || die "No face is enrolled. Run 'enroll' first."
}

enroll() {
    echo
    echo "Open the camera shutter and look at the camera from your normal distance."
    read -r -p "Press Enter when you are ready. "
    sudo x1c11-face enroll "$USER" || die "Your face was not enrolled. See the line above."
}

try_face() {
    local i ok=0
    echo
    echo "Testing 3 times. Keep looking at the camera."
    for i in 1 2 3; do
        if x1c11-face test; then ok=$((ok + 1)); fi
        sleep 1
    done
    echo "Recognized $ok of 3 times."
    [ "$ok" -ge 2 ] || die "That is too unreliable. Nothing was turned on. Try: bash $0 enroll"
}

case "${1:-}" in
setup)
    [ -e /sys/bus/i2c/devices/i2c-OVTI9234:00/driver ] || die "The IR camera is not running. Run ir-camera-driver.sh first."
    [ -d "$SRC/tools" ] || die "$SRC is empty. Run: git submodule update --init"
    bash "$SRC/tools/fetch-models.sh"
    sudo apt-get install -y --no-install-recommends python3-opencv python3-numpy v4l-utils
    sudo "$SRC/tools/face-install.sh" install

    install_helpers
    tune
    enroll
    try_face
    echo
    echo "Done. Your face is not used anywhere yet. Next: bash $0 lock"
    ;;

enroll)
    command -v x1c11-face >/dev/null || die "Run 'setup' first."
    enroll
    try_face
    ;;

lock)
    need_face
    install_helpers
    tune
    apply "$GDM" on
    echo "Done. Lock the screen with Super+L, press a key, and look at the camera."
    echo "It tries for 30 seconds. To start again after that: Esc, then any key."
    ;;

window|1password)
    need_face
    [ -e "$POLKIT" ] || die "Run fingerprint-window.sh fingerprint first."
    sudo install -o root -g root -m 0755 "$HERE/face-or-finger.py" "$BOTH"
    mkdir -p "$EXT_DIR"
    cp "$HERE/$EXT/metadata.json" "$HERE/$EXT/extension.js" "$EXT_DIR/"

    # GNOME finds a new extension only at login.
    how="press Enter"
    if ! gnome-extensions enable "$EXT" 2>/dev/null; then how="type y and press Enter"; fi

    cp "$POLKIT" "$tmp/before"
    apply "$POLKIT" on
    since=$(date +%s)
    echo "Test: a window will open. Look at the camera. When it says your face is recognized, $how."
    if ! pkexec /usr/bin/true; then
        sudo install -o root -g root -m 0644 "$tmp/before" "$POLKIT"
        die "The test did not pass, so the previous setup is back."
    fi
    seen=$(journalctl -t face-or-finger --since "@$since" -o cat --no-pager 2>/dev/null || true)
    if grep -qx "polkit-1 for $USER: face confirmed" <<<"$seen"; then
        echo "Done. The window accepted your face."
    else
        echo "The window works, but this time it did not use your face. Log: ${seen:-nothing}"
    fi
    if [ "$how" != "press Enter" ]; then
        echo
        echo "To use Enter alone, log out and in once, then run: gnome-extensions enable $EXT"
        echo "Until then, y and Enter confirms your face."
    fi
    ;;

off)
    face_off
    echo "Done. The lock screen and the password window no longer use your face."
    echo "If you turned it on for sudo: bash sudo.sh fingerprint"
    ;;

remove)
    ! grep -q x1c11-ir/ /etc/pam.d/sudo || die "sudo still uses your face. First run: bash sudo.sh fingerprint"
    face_off
    rm -rf "$EXT_DIR"
    sudo rm -f "$UNIT"
    sudo "$SRC/tools/face-install.sh" remove --purge
    echo "Done. The face service and your enrolled face are gone."
    ;;

*) die "Use: bash $0 setup | enroll | lock | window | off | remove" ;;
esac
