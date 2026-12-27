#!/usr/bin/env bash
# Make the 5G modem start reliably at every boot.
#
#   bash unlock.sh install   use the new unlock program, and test it
#   bash unlock.sh check     after a reboot: did the unlock work?
#   bash unlock.sh undo      go back to ModemManager's own unlock script
#
# The modem is locked after every power-on. ModemManager's own script unlocks it
# over the AT port, but ModemManager reads that port at the same moment and often
# takes the modem's answer away. The script then waits until it is stopped after
# 5 seconds, and 5G stays off. The new program asks over the MBIM port, where each
# program gets its own answers. The unlock itself is the same.
#
# Changes only one file: /etc/ModemManager/fcc-unlock.d/14c3:4d75
set -euo pipefail

TARGET=/etc/ModemManager/fcc-unlock.d/14c3:4d75
ORIGINAL=/usr/share/ModemManager/fcc-unlock.available.d/14c3:4d75

die() { echo "STOP: $*" >&2; exit 1; }

put_back() {
    sudo rm -f "$TARGET"
    sudo ln -s "$ORIGINAL" "$TARGET"
}

modem_state() {
    local out
    out=$(mmcli -m any --output-keyvalue 2>/dev/null) || { echo "no modem found"; return; }
    awk -F' *: *' '$1 == "modem.generic.state" { print $2 }' <<<"$out"
}

program() {
    cat <<'PYTHON'
#!/usr/bin/python3 -I
"""Unlocks the Fibocom FM350-GL 5G modem. Made by modem/unlock.sh.

ModemManager starts this with: <D-Bus path> <port> [<port>...]
and stops it after 5 seconds. Exit status 0 means unlocked.
Same calculation as ModemManager's fcc-unlock.available.d/14c3 script.
"""
import hashlib, os, re, signal, subprocess, sys, syslog, time

LAST_START = 3.5  # seconds: no new try after this


def ask_mbim(device, command):
    done = subprocess.run(["/usr/bin/mbimcli", "-p", "-d", device, f"--fibocom-set-at-command={command}"],
                          stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=1.5)
    return done.stdout + done.stderr


def ask_at(device, command):
    """Backup way. Each read takes a whole message, so no other program gets the rest of it."""
    def stop(*_):
        raise TimeoutError("no answer")

    answer = b""
    signal.signal(signal.SIGALRM, stop)
    fd = os.open(device, os.O_RDWR | os.O_NOCTTY)
    try:
        signal.setitimer(signal.ITIMER_REAL, 0.5)
        os.write(fd, command.encode() + b"\r")
        while not re.search(rb"OK\r|ERROR", answer):
            answer += os.read(fd, 4096)
    except TimeoutError:
        pass
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        os.close(fd)
    return answer.decode("ascii", "replace")


def unlock(ask, device):
    answer = ask(device, "AT+GTFCCLOCKGEN")
    challenge = re.search(r"\+GTFCCLOCKGEN:\s*0x([0-9a-fA-F]{1,8})\b", answer)
    if not challenge:
        return "no challenge: " + (" ".join(answer.split())[:80] or "no answer")
    digest = hashlib.sha256(bytes.fromhex(challenge[1].zfill(8) + "3df8c719")).digest()
    answer = ask(device, f"AT+GTFCCLOCKVER={int.from_bytes(digest[:4], 'big')}")
    if re.search(r"\+GTFCCLOCKVER:\s*1\b", answer):
        return None
    return "not confirmed: " + (" ".join(answer.split())[:80] or "no answer")


def main():
    start = time.monotonic()
    ways = []
    for port in sys.argv[2:]:
        try:
            with open(f"/sys/class/wwan/{port}/type") as f:
                kind = f.read().strip()
        except OSError:
            continue
        if kind in ("MBIM", "AT"):
            ways.append((kind, {"MBIM": ask_mbim, "AT": ask_at}[kind], "/dev/" + port))
    ways.sort(key=lambda way: way[0] != "MBIM")

    def log(text):
        print(text, flush=True)
        syslog.syslog(text)

    syslog.openlog("modem-unlock")
    tries = 0
    while ways:
        for kind, ask, device in ways:
            if tries and time.monotonic() - start > LAST_START:
                log(f"failed after {tries} tries")
                return 1
            tries += 1
            try:
                problem = unlock(ask, device)
            except (OSError, subprocess.SubprocessError) as e:
                problem = f"{type(e).__name__}: {e}"[:120]
            if problem is None:
                log(f"unlocked over {kind}, try {tries}, {time.monotonic() - start:.2f} s")
                return 0
            log(f"try {tries} over {kind}: {problem}")
        time.sleep(0.1)
    log("failed: no usable port")
    return 2


if __name__ == "__main__":
    sys.exit(main())
PYTHON
}

test_program() { # Runs it 5 times with the same limits that ModemManager has.
    local i ports=()
    for i in /sys/class/wwan/*/type; do
        case "$(cat "$i")" in MBIM|AT) i=${i%/type}; ports+=("${i##*/}") ;; esac
    done
    [ "${#ports[@]}" -gt 0 ] || { echo "The modem has no command ports."; return 1; }
    for i in 1 2 3 4 5; do
        sudo systemd-run --quiet --wait --pipe --collect \
            -p NoNewPrivileges=yes -p ProtectSystem=true -p ProtectHome=true -p PrivateTmp=true \
            -p "CapabilityBoundingSet=CAP_SYS_ADMIN CAP_NET_ADMIN" \
            -p "RestrictAddressFamilies=AF_NETLINK AF_UNIX AF_QIPCRTR" \
            "$TARGET" test "${ports[@]}" </dev/null || return 1
    done
}

[ "$(id -u)" -ne 0 ] || die "Run this without sudo. It asks for your password itself."
case "${1:-}" in
    install)
        [ -e "$ORIGINAL" ] || die "ModemManager's own unlock script is missing: $ORIGINAL"
        [ -x /usr/bin/mbimcli ] || die "mbimcli is missing. Install it with: sudo apt install libmbim-utils"
        new=$(mktemp)
        trap 'rm -f "$new"' EXIT
        program >"$new"
        sudo rm -f "$TARGET"
        sudo install -o root -g root -m 755 "$new" "$TARGET" || { put_back; die "Could not install it. The old script is back."; }
        echo "Testing the new program 5 times:"
        if ! test_program; then
            put_back
            die "The test failed, so the old script is back. See the output above."
        fi
        if [ "$(modem_state)" = disabled ]; then
            echo "The modem is off. Switching it on:"
            mmcli -m any --enable || true
        fi
        echo "Modem state: $(modem_state)"
        echo
        echo "Done. Reboot when it suits you, then run:  bash $0 check"
        ;;
    check)
        if [ -L "$TARGET" ] || [ ! -e "$TARGET" ]; then die "The new program is not installed."; fi
        echo "Unlocks since the last boot ($(uptime -s)):"
        journalctl -b -t modem-unlock --no-pager -o short -q | sed 's/^/  /'
        mm=$(journalctl -b -u ModemManager --no-pager -q)
        echo "Unlocks that ModemManager had to stop: $(grep -c 'forcing exit on fcc unlock' <<<"$mm" || true)"
        echo "Modem state: $(modem_state)   (registered or connected = working)"
        ;;
    undo)
        [ -e "$ORIGINAL" ] || die "ModemManager's own unlock script is missing: $ORIGINAL"
        put_back
        echo "ModemManager's own unlock script is back."
        ;;
    *) die "Use: bash $0 install | check | undo" ;;
esac
