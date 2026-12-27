#!/usr/bin/env bash
# Read the hidden motion sensors, and find out if the 5G modem's GPS works.
#
#   bash sensor-check.sh                 both (about 1.5 minutes, up to 4)
#   bash sensor-check.sh motion          only the motion and presence sensors (20 s)
#   bash sensor-check.sh gps [SECONDS]   only GPS (up to 180 s; stops after 60 s
#                                        if there is no satellite signal at all)
#
# GPS needs a view of the sky: put the laptop next to a window or go outside.
# With the GPS port from modem/gps.sh, mobile data keeps working during the test. Without
# it, mobile data stops for the test and is connected again afterwards.
#
# Nothing is installed. Sensors and GPS are switched off again at the end, also
# after Ctrl+C. The result is saved in sensor-check.log next to this script.
# Your position is only shown on the screen, never written to the log.
set -euo pipefail

die() { echo "STOP: $*" >&2; exit 1; }

[ "$(id -u)" -ne 0 ] || die "Run this without sudo. It asks for your password itself."
mode=${1:-all}
seconds=${2:-180}
case "$mode" in all|motion|gps) ;; *) die "Use: bash $0 [motion | gps [SECONDS]]" ;; esac
[[ "$seconds" =~ ^[0-9]{1,4}$ ]] || die "SECONDS must be a number."
! systemctl is-active --quiet x1c11-presenced.service || die "The presence service uses the sensors. Stop it first."

LOG="$(cd "$(dirname "$0")" && pwd)/sensor-check.log"
umask 077
sudo -v

# -u: show lines at once.  tee -i: keep the log going while Ctrl+C cleans up.
sudo python3 -I -u - "$mode" "$seconds" <<'PYTHON' | tee -i "$LOG"
import glob, os, re, select, signal, struct, subprocess, sys, time

undo = []  # what to switch back at the end, newest first


def say(text=""):
    print(text, flush=True)


def live(text):  # one line that keeps changing, on the screen only
    if sys.stderr.isatty():
        sys.stderr.write("\r\033[K" + text[:150])
        sys.stderr.flush()


def read(path):
    with open(path) as f:
        return f.read().strip()


def write(path, value):
    with open(path, "w") as f:
        f.write(str(value))


def median(values):
    return sorted(values)[len(values) // 2]


# ---------------------------------------------------------------- BIOS settings
def bios():
    say("== BIOS settings ==")
    base = "/sys/class/firmware-attributes/thinklmi/attributes/"
    for name in ("WirelessWANAccess", "NfcAccess", "UserPresenceSensing", "BottomCoverTamperDetected"):
        try:
            say(f"  {name}: {read(base + name + '/current_value')}")
        except OSError as e:
            say(f"  {name}: cannot read ({e.strerror})")
    say()


# ---------------------------------------------------------------- Sensor hub
class HubSensor:
    """One sensor of the kernel's hid_sensor_custom driver.

    The device gives records: u32 usage, u64 time, u32 length, then the report.
    Report: byte 0 state, byte 1 event (5 = answer to a poll, always empty),
    bytes 2-25 timestamps, then the values.
    """

    def __init__(self, path, name):
        self.path, self.name = path, name
        self.fd, self.pending = None, b""
        self.payloads = []

    def start(self):
        self.fd = os.open("/dev/" + os.path.basename(self.path), os.O_RDONLY | os.O_NONBLOCK)
        undo.append(lambda: os.close(self.fd))
        before = read(self.path + "/enable_sensor")
        undo.append(lambda: write(self.path + "/enable_sensor", before))
        write(self.path + "/enable_sensor", 1)

    def receive(self):
        try:
            self.pending += os.read(self.fd, 4096)
        except BlockingIOError:
            return
        while len(self.pending) >= 16:
            length = struct.unpack_from("<I", self.pending, 12)[0]
            if length > 4096:  # out of step: drop it and start again
                self.pending = b""
                return
            if len(self.pending) < 16 + length:
                return
            report = self.pending[16:16 + length]
            self.pending = self.pending[16 + length:]
            if len(report) > 26 and report[1] != 5:
                self.payloads.append(report[26:])


class Accelerometer(HubSensor):
    def values(self):  # three axes in g (the driver says: steps of 10^-6)
        return [tuple(v / 1e6 for v in struct.unpack_from("<3i", p)) for p in self.payloads if len(p) >= 12]


def meaning(name, p):
    """Text for a sensor's last values. The byte meanings were worked out on a Gen 11."""
    if name == "Biometric Presence Sensor" and len(p) >= 7:
        return ("person seen" if p[4] else "nobody seen") + (", facing the screen" if p[6] == 2 else "")
    if name == "Lattice CLNX Brightness Sensor":
        return {1: "camera view is clear", 2: "cannot see (shutter closed or dark)"}.get(p[0], f"value {p[0]}")
    return p.hex(" ")


def start_hinge():
    """Returns the hinge sensor's file, or None."""
    for dev in glob.glob("/sys/bus/iio/devices/iio:device*"):
        if read(dev + "/name") != "hinge":
            continue
        for item in ("in_angl0", "in_angl1", "in_angl2", "in_timestamp"):
            switch = f"{dev}/scan_elements/{item}_en"
            undo.append(lambda s=switch, b=read(switch): write(s, b))
            write(switch, 1)
        fd = os.open("/dev/" + os.path.basename(dev), os.O_RDONLY | os.O_NONBLOCK)
        undo.append(lambda: os.close(fd))
        undo.append(lambda: write(dev + "/buffer/enable", 0))
        write(dev + "/buffer/enable", 1)
        return fd
    return None


def motion(seconds=20):
    say("== Motion and presence sensors ==")
    sensors, accels = [], []
    for path in sorted(glob.glob("/sys/bus/platform/devices/HID-SENSOR-2000e1.*.auto")):
        label = glob.glob(path + "/feature-*-200301/*-value")
        if not label:
            continue
        name = "".join(chr(int(c)) for c in read(label[0]).split() if int(c))
        if "Accelerometer" in name:
            maker = glob.glob(path + "/feature-*-200306/*-value")[0]
            name = "".join(chr(int(c)) for c in read(maker).split() if int(c)).replace(" Sensor", "")
            sensor = Accelerometer(path, name)
            accels.append(sensor)
        else:
            sensor = HubSensor(path, name)
        try:
            sensor.start()
            sensors.append(sensor)
        except OSError as e:
            say(f"  {name}: cannot start ({e.strerror})")
            accels = [a for a in accels if a is not sensor]
    hinge, angles = None, []
    try:
        hinge = start_hinge()
    except OSError as e:
        say(f"  Hinge angle: cannot start ({e.strerror})")

    say(f"  For {seconds} seconds: tilt the laptop, move the screen back and forth, shake it gently.")
    say("  Don't close the lid all the way, or the laptop goes to sleep.")
    poller = select.poll()
    by_fd = {s.fd: s for s in sensors}
    for fd in [*by_fd, *([hinge] if hinge is not None else [])]:
        poller.register(fd, select.POLLIN)
    end, shown = time.monotonic() + seconds, 0
    while (left := end - time.monotonic()) > 0:
        for fd, event in poller.poll(200):
            if not event & select.POLLIN:
                poller.unregister(fd)
            elif fd == hinge:
                try:
                    data = os.read(hinge, 24 * 64)
                except BlockingIOError:
                    continue
                angles += [struct.unpack_from("<3h", bytes(data[i + k] for k in (0, 1, 4, 5, 8, 9)))
                           for i in range(0, len(data) - 23, 24)]
            else:
                by_fd[fd].receive()
        if time.monotonic() - shown > 0.2:
            shown = time.monotonic()
            parts = [f"{a.name} " + " ".join(f"{v:+.2f}" for v in a.values()[-1]) for a in accels if a.payloads]
            if angles:
                parts.append(f"hinge {angles[-1][0]} deg")
            live("  " + " | ".join([*parts, f"{left:.0f} s left"]))
    live("")

    for a in accels:
        v = a.values()
        if not v:
            say(f"  NO DATA  {a.name} accelerometer")
            continue
        pull = median([(x * x + y * y + z * z) ** 0.5 for x, y, z in v])
        moved = max(max(axis) - min(axis) for axis in zip(*v))
        verdict = "WORKS   " if 0.8 < pull < 1.2 else "STRANGE "
        say(f"  {verdict} {a.name} accelerometer: {len(v)} readings, gravity {pull:.2f} g (should be about 1), "
            f"largest change {moved:.2f} g")
    if angles:
        first = [a[0] for a in angles]
        works = "WORKS   " if any(first) else "ZERO    "
        say(f"  {works} Hinge angle: {min(first)} to {max(first)} degrees, {len(first)} readings")
    else:
        say("  NO DATA  Hinge angle")
    for s in sensors:
        if s not in accels:
            say(f"  {'REPORTS ' if s.payloads else 'silent  '} {s.name}"
                + (f": {len(s.payloads)}x, last: {meaning(s.name, s.payloads[-1])}" if s.payloads else ""))
    say("  (silent is normal for sensors that only report when something happens)")
    say()


# ---------------------------------------------------------------- GPS
class Modem:
    """Sends AT commands and collects the answers."""

    def __init__(self, path):
        self.fd = os.open(path, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
        self.pending = b""

    def lines(self, timeout):
        """Complete lines that arrive within the timeout. Returns early when there are some."""
        end = time.monotonic() + timeout
        while (left := end - time.monotonic()) > 0:
            if not select.select([self.fd], [], [], left)[0]:
                break
            try:
                data = os.read(self.fd, 4096)
            except BlockingIOError:
                continue
            if not data:
                raise OSError("the modem closed the connection")
            *done, self.pending = re.split(rb"[\r\n]+", self.pending + data)
            found = [d.decode("ascii", "replace").strip() for d in done if d.strip()]
            if found:
                return found
        return []

    def ask(self, command, timeout=5):
        """Returns (worked, answer lines)."""
        while self.lines(0.1):
            pass
        self.pending = b""
        os.write(self.fd, command.encode() + b"\r\n")
        answer, end = [], time.monotonic() + timeout
        while (left := end - time.monotonic()) > 0:
            for line in self.lines(left):
                if line == "OK":
                    return True, answer
                if line == "ERROR" or re.match(r"\+CM[ES] ERROR", line):
                    return False, [*answer, line]
                if line != command and "$" not in line:  # "$": GPS data, it holds the position
                    answer.append(line)
        return False, [*answer, "no answer"]


class Position:
    """Collects what the GPS receiver says (NMEA sentences)."""
    SYSTEMS = {"GP": "GPS", "GL": "GLONASS", "GA": "Galileo", "GB": "BeiDou", "BD": "BeiDou",
               "GQ": "QZSS", "QZ": "QZSS"}

    def __init__(self):
        self.sentences, self.satellites, self.fix, self.fixed_at = 0, {}, None, None

    def feed(self, line):
        """True if the line was a valid sentence."""
        m = re.search(r"\$([A-Z]{2})([A-Z]{3}),([^*$]*)\*([0-9A-Fa-f]{2})", line)
        if not m:
            return False
        check = 0
        for c in m.group(0)[1:-3]:
            check ^= ord(c)
        if check != int(m.group(4), 16):
            return False
        self.sentences += 1
        system, kind, f = m.group(1), m.group(2), m.group(3).split(",")
        if kind == "GSV":
            for i in range(3, len(f) - 3, 4):
                if f[i]:
                    signal_strength = int(f[i + 3]) if f[i + 3].isdigit() else 0
                    key = (self.SYSTEMS.get(system, system), f[i])
                    self.satellites[key] = max(signal_strength, self.satellites.get(key, 0))
        elif kind == "GGA" and len(f) > 8 and f[5] not in ("", "0") and f[1] and f[3]:
            self.fix = (self.degrees(f[1], f[2]), self.degrees(f[3], f[4]), int(f[6] or 0))
            self.fixed_at = self.fixed_at or time.monotonic()
        return True

    @staticmethod
    def degrees(value, side):  # 3730.1234 -> 37 degrees, 30.1234 minutes
        whole, minutes = divmod(float(value), 100)
        return (whole + minutes / 60) * (-1 if side in "SW" else 1)

    def heard(self):
        return {k: v for k, v in self.satellites.items() if v > 0}


def at_port():
    for path in sorted(glob.glob("/sys/class/wwan/*/type")):
        if read(path) == "AT":
            return "/dev/" + path.split("/")[-2]
    return None


def reconnect(connections):
    """Mobile data that was on before the test, once the modem is back."""
    for uuid in connections:
        say("  Connecting mobile data again...")
        for _ in range(10):
            time.sleep(3)
            if not subprocess.run(["nmcli", "--wait", "20", "connection", "up", uuid], stdin=subprocess.DEVNULL,
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode:
                break
        else:
            raise OSError("mobile data did not connect again, switch it on yourself")


def pause_modemmanager():
    """Makes ModemManager let go of the modem until undo runs. False if it refuses."""
    if subprocess.run(["systemctl", "is-active", "--quiet", "ModemManager"]).returncode:
        return True
    listed = subprocess.run(["nmcli", "-t", "-f", "UUID,TYPE", "connection", "show", "--active"],
                            stdin=subprocess.DEVNULL, capture_output=True, text=True).stdout
    active = [line.split(":")[0] for line in listed.splitlines() if line.endswith(":gsm")]
    p = subprocess.Popen(["mmcli", "-m", "any", "--inhibit"], stdin=subprocess.DEVNULL,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)

    def release():
        p.terminate()
        p.wait(10)

    undo.append(release)
    undo.insert(undo.index(release), lambda: reconnect(active))
    os.set_blocking(p.stdout.fileno(), False)
    output, end = b"", time.monotonic() + 20
    while time.monotonic() < end:
        if select.select([p.stdout], [], [], 0.5)[0]:
            chunk = os.read(p.stdout.fileno(), 4096)
            output += chunk
            if b"successfully inhibited" in output:
                time.sleep(1)
                return True
            if not chunk:
                break
    say(f"  ModemManager did not let go of the modem: {output.decode(errors='replace').strip() or 'no answer'}")
    return False


def gps(seconds):
    say("== GPS in the 5G modem ==")
    own_port = sorted(glob.glob("/dev/gnss*"))  # from modem/gps.sh
    port = own_port[0] if own_port else at_port()
    if not port:
        say("  NO MODEM  There is no command port. Is the modem switched on in the BIOS?")
        return
    say(f"  Using {port}" + (", the modem's GPS port" if own_port else ", the modem's normal command port"))
    if not own_port and not pause_modemmanager():
        return
    modem = Modem(port)
    undo.append(lambda: os.close(modem.fd))
    wait = 2 if own_port else 5
    try:
        worked, answer = modem.ask("AT", wait)
    except OSError as e:
        say(f"  NOT OPEN  The modem does not accept anything on {port} ({e.strerror}).")
        return
    if not worked and not own_port:  # the GPS port may not know the plain "AT"
        say(f"  NO ANSWER  The modem does not answer on {port}: {answer[-1]}")
        return

    worked, commands = modem.ask("AT+CLAC", 5 if own_port else 20)
    known = sorted({c for line in commands for c in re.findall(r"[+*^%$&]?[A-Z][A-Z0-9_]+", line.upper())
                    if re.search(r"GPS|GNSS|NMEA|LOCAT", c)})
    say(f"  GPS commands the modem lists: {', '.join(known) if known else 'none'}"
        + ("" if worked else f" (list: {commands[-1]})"))
    for question in ("AT+GTGPSSWITCH?", "AT+GTGPSPOWER?", "AT+GTGPSPOWER=?", "AT+GTFMODE?"):
        worked, answer = modem.ask(question, wait)
        say(f"  {question:17} -> {' '.join(answer) or 'OK'}")
        if question == "AT+GTGPSSWITCH?" and worked and re.search(r":\s*0", " ".join(answer)):
            say("  RESULT: GPS is locked off in the modem (GTGPSSWITCH is 0). That setting is permanent,")
            say("          so this script leaves it alone.")
            return
        if question == "AT+GTGPSPOWER?":
            was_on = worked and bool(re.search(r":\s*1", " ".join(answer)))

    if not was_on:
        def power_off():
            if not modem.ask("AT+GTGPSPOWER=0", 10)[0] and worked:
                raise OSError("the modem did not confirm that GPS is off")

        undo.append(power_off)
        worked, answer = modem.ask("AT+GTGPSPOWER=1", 10)
        say(f"  AT+GTGPSPOWER=1   -> {' '.join(answer) or 'OK'}")
        if not worked and not own_port:
            say("  RESULT: The modem refuses to switch GPS on through this port.")
            return

    say(f"  {'GPS is on. ' if was_on or worked else ''}Listening for up to {seconds} seconds. Keep the laptop near a window or outside.")
    position, others = Position(), set()
    start = time.monotonic()
    while (gone := time.monotonic() - start) < seconds:
        for line in modem.lines(1):
            if not position.feed(line):
                # Only the first word: the rest could hold a position or a cell ID.
                others.add(re.split(r"[:,=\s]", line)[0][:20])
        heard = position.heard()
        text = f"  {gone:.0f} s | satellites {len(position.satellites)}, with signal {len(heard)}"
        if position.fix:
            text += f" | {position.fix[0]:.5f}, {position.fix[1]:.5f}"
        live(text)
        if position.fixed_at and time.monotonic() - position.fixed_at > 5:
            break
        # Finding a position can take minutes, but the first signals show up much sooner.
        if gone > 20 and not position.sentences or gone > 60 and not heard:
            break
    live("")

    heard = position.heard()
    if others:
        say(f"  Other messages from the modem: {', '.join(sorted(others))}")
    if position.satellites:
        systems = sorted({system for system, _ in position.satellites})
        say(f"  Satellites: {len(position.satellites)} ({', '.join(systems)}), {len(heard)} with a signal"
            + (f", best {max(heard.values())} dB" if heard else ""))
    if position.fix:
        say(f"  RESULT: GPS WORKS. Position found after {position.fixed_at - start:.0f} s "
            f"with {position.fix[2]} satellites.")
        lat, lon, _ = position.fix
        print(f"  Position (not in the log): {lat:.5f}, {lon:.5f}", file=sys.stderr)
    elif heard:
        say("  RESULT: The receiver and its antenna work. It needs a better view of the sky, or more time.")
    elif position.sentences:
        say(f"  RESULT: The receiver works ({position.sentences} messages) but hears no satellite.")
        say("          Try outside. If it stays like this, the GPS antenna may not be connected.")
    else:
        say("  RESULT: No GPS data arrives on this port." + ("" if own_port else " The data probably uses a"))
        if not own_port:
            say("          separate port that Ubuntu's driver does not offer (see modem/gps.sh).")


# ---------------------------------------------------------------- Main
def main():
    mode, seconds = sys.argv[1], int(sys.argv[2])

    def stop(*_):
        raise KeyboardInterrupt

    for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(s, stop)
    status, failed = 0, []

    def switch_back():
        while undo:
            action = undo.pop()
            try:
                action()
            except Exception as e:
                failed.append(e)
                say(f"  Warning: could not switch something back: {e}")

    try:
        if mode in ("all", "motion"):
            bios()
            motion()
            switch_back()
        if mode in ("all", "gps"):
            gps(seconds)
    except KeyboardInterrupt:
        live("")
        say("  Stopped.")
        status = 130
    except OSError as e:
        live("")
        say(f"  STOP: {e}")
        status = 1
    finally:
        for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(s, signal.SIG_IGN)
        switch_back()
    say("Everything is switched back." if not failed else "Not everything is switched back. A restart fixes that.")
    sys.exit(status)


if __name__ == "__main__":
    main()
PYTHON

echo "Saved in $LOG"
