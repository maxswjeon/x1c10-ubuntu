#!/usr/bin/env bash
# Use Gaze (face recognition) with the built-in infrared (IR) camera.
#
#   bash gaze-ir.sh install   install the IR bridge and Gaze
#   bash gaze-ir.sh test      enroll your face in Gaze, then test it 3 times
#   bash gaze-ir.sh measure [N]   N tests in a row (10) with Gaze's scores for each one,
#                             to see how often and why it fails. Also try it with a photo.
#   bash gaze-ir.sh use       let Gaze check your face at the lock screen, for sudo and in the
#                             password window, wherever ir-face.sh and sudo.sh turned it on
#   bash gaze-ir.sh back      use the face service of the ir-camera project again
#   bash gaze-ir.sh undo      remove the bridge. Gaze has its own command for removing
#                             itself and the face enrolled in it: gaze uninstall
#
# Only "use" changes a login, and only who looks at the face. The rest stays: face or
# finger at the same time, Enter to confirm, sudo only in a terminal window you typed in.
# Run ir-camera-driver.sh first, and ir-face.sh setup before "use".
#
# Gaze can't open this camera itself. gaze-ir/ir-bridge.py shows it the pictures as a
# normal camera, /dev/video42, and switches the sensor and the IR light on only while
# Gaze is looking. Only root can use that camera.
set -euo pipefail

HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
IRLED="${HERE%/*}/ir-camera/userspace/irled.py"
UNIT=/etc/systemd/system/x1-ir-bridge.service
RULE=/etc/udev/rules.d/71-x1-ir-bridge.rules
NODE=/dev/video42
HELPERS=/usr/local/libexec/x1c11-ir      # installed by ir-face.sh and sudo.sh
CONF=/etc/gaze/config.toml
KEYRING=/usr/share/keyrings/gundulabs-archive-keyring.gpg
LIST=/etc/apt/sources.list.d/gundulabs.list
KEY_FPR=505AC1C71AFEDBD5555235F6CB4FA24E5C1C7C98

die() { echo "STOP: $*" >&2; exit 1; }

[ "$(id -u)" -ne 0 ] || die "Run this without sudo. It asks for your password itself."

pam_state() { cat /etc/pam.d/common-* /etc/pam.d/sudo /etc/pam.d/gdm-password /etc/pam.d/polkit-1 2>/dev/null | sha256sum; }

install_bridge() {
    [ -e /sys/bus/i2c/devices/i2c-OVTI9234:00/driver ] || die "The IR camera is not running. Run ir-camera-driver.sh first."
    [ -f "$IRLED" ] || die "ir-camera is empty. Run: git submodule update --init"
    modinfo v4l2loopback >/dev/null 2>&1 || die "This kernel has no v4l2loopback module."
    sudo apt-get install -y python3-numpy v4l-utils

    sudo install -D -o root -g root -m 0644 "$IRLED" /usr/local/lib/x1-ir-bridge/irled.py
    sudo install -D -o root -g root -m 0755 "$HERE/gaze-ir/ir-bridge.py" /usr/local/libexec/x1-ir-bridge/ir-bridge
    sudo install -o root -g root -m 0644 "$HERE/gaze-ir/71-x1-ir-bridge.rules" "$RULE"
    sudo install -o root -g root -m 0644 "$HERE/gaze-ir/x1-ir-bridge.service" "$UNIT"
    sudo udevadm control --reload
    sudo systemctl daemon-reload
    sudo systemctl enable x1-ir-bridge.service
    sudo systemctl restart x1-ir-bridge.service || die "The bridge did not start: journalctl -u x1-ir-bridge -n 20"
    [ -e "$NODE" ] || die "$NODE is missing: journalctl -u x1-ir-bridge -n 20"
    if [ -r "$NODE" ] || [ -w "$NODE" ]; then
        sudo systemctl disable --now x1-ir-bridge.service
        die "$NODE is open to normal users, so the bridge is switched off again."
    fi
    echo "OK  the bridge is running and only root can use it."
}

install_gaze() {
    local fprs before
    # shellcheck source=/dev/null
    [ "$(. /etc/os-release && echo "$VERSION_CODENAME")" = resolute ] || die "This is written for Ubuntu 26.04."
    [ -e /dev/tpmrm0 ] || die "No TPM found. Gaze needs it to encrypt your face data."
    curl -fsSL -o "$work/key.gpg" https://packages.gundulabs.com/keys/gundulabs-repo.gpg
    fprs=$(gpg --batch --show-keys --with-colons "$work/key.gpg" | awk -F: '$1 == "pub" { p = 1 } $1 == "fpr" && p { print $10; p = 0 }')
    [ "$fprs" = "$KEY_FPR" ] || die "The Gaze signing key is not the expected one. Gaze was not installed."

    # Keeps Gaze out of the login files. Has to exist before the package is installed.
    sudo install -d -m 0755 /etc/gaze
    sudo touch /etc/gaze/pam.optout
    before=$(pam_state)

    sudo install -o root -g root -m 0644 "$work/key.gpg" "$KEYRING"
    echo "deb [arch=amd64 signed-by=$KEYRING] https://packages.gundulabs.com/deb resolute main" | sudo tee "$LIST" >/dev/null
    sudo apt-get update -o Dir::Etc::SourceList="$LIST" -o Dir::Etc::SourceParts=- -o APT::Get::List-Cleanup=0
    sudo apt-get install -y gaze
    # Also record the choice, or an update of another package could turn it on later.
    sudo pam-auth-update --disable gaze gaze-simultaneous gaze-retry
    [ "$(pam_state)" = "$before" ] || die "A login file in /etc/pam.d changed. Check it before you log out: ls -lt /etc/pam.d"
    echo "OK  Gaze is installed and the login files are unchanged."
}

option() { # $1 = section, $2 = key, $3 = value. Sets it in Gaze's config, commented out or not.
    awk -v section="[$1]" -v key="$2" -v value="$3" '
        /^\[/ { if (here && !done) { print key " = " value; done = 1 } here = ($0 == section) }
        here && !done && $0 ~ "^(# *)?" key " *=" { print key " = " value; done = 1; next }
        { print }
        END { if (here && !done) { print key " = " value; done = 1 } exit !done }
    ' "$work/config" >"$work/config.new" || die "Gaze's config has no section [$1]."
    mv "$work/config.new" "$work/config"
}

configure() {
    sudo cat "$CONF" >"$work/config"
    option cameras rgb '""'                                         # IR only
    option cameras ir "\"$NODE\""
    option cameras ir_source_marker '"/run/x1-ir-bridge/source"'
    option security level '"high"'                                  # better model, stricter
    option liveness ir_model true                                   # also check that it is no photo
    sudo install -o root -g root -m 0644 "$work/config" "$CONF"
    echo "Gaze downloads its models now (about 300 MB, only once)."
    sudo systemctl restart gazed || die "Gaze did not start: journalctl -u gazed -n 20"
}

case "${1:-}" in
install)
    work=$(mktemp -d)       # small files in /tmp, cleared at the next boot
    install_bridge
    install_gaze
    configure
    echo
    echo "Done. Next: bash $0 test"
    ;;

test)
    command -v gaze >/dev/null || die "Run 'install' first."
    systemctl is-active --quiet gazed || die "Gaze is not running: journalctl -u gazed -n 20"
    systemctl is-active --quiet x1-ir-bridge || die "The bridge is not running: journalctl -u x1-ir-bridge -n 20"
    since=$(date +%s)
    gaze doctor || true
    echo
    faces=$(gaze list-faces --json)
    if grep -q '"faces":\[\]' <<<"$faces"; then
        echo "Open the camera shutter and follow the prompts."
        gaze add-face default || die "Your face was not enrolled."
    fi
    ok=0
    for i in 1 2 3; do
        read -r -p "Test $i of 3: look at the camera and press Enter. "
        if gaze test -v; then ok=$((ok + 1)); fi
    done
    echo
    echo "Recognized $ok of 3 times. The camera during this test:"
    journalctl -u x1-ir-bridge --since "@$since" -o cat --no-pager | sed 's/^/  /'
    echo "Try it again in the dark, and with a photo of you: a photo must not pass."
    ;;

measure)
    count=${2:-10}
    [[ "$count" =~ ^[1-9][0-9]?$ ]] || die "Use: bash $0 measure [1-99]"
    command -v gaze >/dev/null || die "Run 'install' first."
    # Only until the end of this test: Gaze writes its scores to the system log.
    detail=/run/systemd/system/gazed.service.d/x1-measure.conf
    normal_log() {
        sudo rm -f /run/systemd/system/gazed.service.d/x1-measure.conf
        sudo systemctl daemon-reload
        sudo systemctl restart gazed
    }
    trap normal_log EXIT
    printf '[Service]\nEnvironment=RUST_LOG=info,gazed=debug\n' | sudo install -D -m 0644 /dev/stdin "$detail"
    sudo systemctl daemon-reload
    sudo systemctl restart gazed
    read -r -p "$count tests, one after another. Look at the camera and press Enter. "
    since=$(date +%s)
    for ((i = 1; i <= count; i++)); do
        if gaze test --silent; then printf 'ok '; else printf 'FAILED '; fi
        sleep 1
    done
    echo
    journalctl -u gazed --since "@$since" -o short-unix --no-pager | python3 -I "$HERE/gaze-ir/scores.py"
    ;;

use)
    command -v gaze >/dev/null || die "Run 'install' first."
    systemctl is-active --quiet gazed x1-ir-bridge || die "Gaze or the bridge is not running."
    [ -x "$HELPERS/face-or-finger" ] && [ -x "$HELPERS/face-unlock" ] ||
        die "Set up the face login first: ir-face.sh setup, ir-face.sh lock and sudo.sh face."
    faces=$(gaze list-faces --json)
    ! grep -q '"faces":\[\]' <<<"$faces" || die "No face is enrolled in Gaze. Run 'test' first."

    sudo install -o root -g root -m 0755 "$HERE/gaze-ir/face-check" "$HELPERS/face-check.gaze"
    read -r -p "Look at the camera and press Enter. "
    # The same call, as root, that the logins will make.
    if ! sudo env PAM_USER="$USER" "$HELPERS/face-check.gaze"; then
        sudo rm -f /usr/local/libexec/x1c11-ir/face-check.gaze
        die "Gaze did not recognize you, so nothing was changed. Sit back a little and try again."
    fi
    sudo mv "$HELPERS/face-check.gaze" "$HELPERS/face-check"
    sudo install -o root -g root -m 0755 "$HERE/ir-face/face-pam" "$HELPERS/face-pam"
    sudo install -o root -g root -m 0755 "$HERE/ir-face/face-unlock" "$HELPERS/face-unlock"
    sudo install -o root -g root -m 0755 "$HERE/face-or-finger.py" "$HELPERS/face-or-finger"
    echo "Done. Gaze checks your face now. Try it: Super+L, and in a new terminal: sudo -k; sudo true"
    echo "Your password and fingerprint work as before. To switch back: bash $0 back"
    ;;

back)
    command -v x1c11-face >/dev/null || die "The other face service is not installed. Run ir-face.sh setup first."
    sudo install -o root -g root -m 0755 "$HERE/ir-face/face-check" "$HELPERS/face-check"
    echo "Done. The face service of the ir-camera project checks your face again."
    ;;

undo)
    ! grep -qs gaze "$HELPERS/face-check" || die "Your logins still use Gaze. First run: bash $0 back"
    sudo systemctl disable --now x1-ir-bridge.service 2>/dev/null || true
    sudo rm -f /etc/systemd/system/x1-ir-bridge.service /etc/udev/rules.d/71-x1-ir-bridge.rules
    sudo rm -f /usr/local/lib/x1-ir-bridge/irled.py /usr/local/libexec/x1-ir-bridge/ir-bridge
    sudo systemctl daemon-reload
    sudo udevadm control --reload
    echo "Done. The bridge is gone. Your login is as before."
    if command -v gaze >/dev/null; then
        echo "Gaze and the face enrolled in it are still there. To remove them: gaze uninstall"
    fi
    ;;

*) die "Use: bash $0 install | test | measure [N] | use | back | undo" ;;
esac
