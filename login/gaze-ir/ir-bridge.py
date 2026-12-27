#!/usr/bin/python3 -I
"""Offers the built-in infrared (IR) camera to Gaze as a normal camera, /dev/video42.

The IR sensor (OV9234) sits behind Intel's IPU6, gives raw 10-bit pictures and has a
separate IR light (LM3643). Gaze can only open a ready-made 8-bit camera. This service
makes a virtual camera (v4l2loopback). While a program watches it, and only then, the
sensor and the light are on.

A virtual camera is only as trustworthy as the program that feeds it:
- Only root can write to it. The service takes away the access that a desktop user
  normally gets to cameras, and stops if that does not work.
- /run/x1-ir-bridge/source tells Gaze which real camera is behind it. systemd deletes
  the file when the service stops, and Gaze then refuses the camera.
- After every use, all stored pictures are overwritten with black. Otherwise the next
  person at the laptop could start with the last pictures of its owner.

ir-bridge.py          run the service
ir-bridge.py --clean  light off, remove the virtual camera (systemd runs this at the end)
"""
import errno
import fcntl
import os
import select
import signal
import socket
import struct
import subprocess
import sys
import time

import numpy as np

sys.path.insert(0, "/usr/local/lib/x1-ir-bridge")
import irled  # noqa: E402  (from the ir-camera submodule)

NUMBER = 42
NODE = f"/dev/video{NUMBER}"
LABEL = b"X1 IR Camera"
MARKER = "/run/x1-ir-bridge/source"
CONTROL = "/dev/v4l2loopback"

CSI = "Intel IPU6 CSI2 0"
CAPTURE = "Intel IPU6 ISYS Capture 0"
FORMAT = "Y10_1X10/644x364"
W, H, STRIDE = 644, 364, 1344       # STRIDE: bytes per line that the sensor side sends
FPS = 30
BUFFERS = 4

MAX_LIGHT = 60          # seconds of IR light for one viewer, then it has to reconnect
FIRST_FRAME = 2.5       # seconds until a camera without pictures counts as failed
TRIES = 3
UNLIT = 4               # pictures after switching the light on that don't show it yet

# 10-bit to 8-bit, the same curve as the ir-camera project: black level 64, gamma 0.6.
CURVE = np.round(255 * np.clip((np.arange(1024) - 64) / 336, 0, 1) ** 0.6).astype(np.uint8)
BLACK = bytes(W * H)


def ioc(direction, kind, number, size):
    return direction << 30 | size << 16 | ord(kind) << 8 | number


# From linux/videodev2.h and v4l2loopback.h, 64-bit layout.
OUTPUT = 2
S_FMT = ioc(3, "V", 5, 208)
S_PARM = ioc(3, "V", 22, 204)
S_CTRL = ioc(3, "V", 28, 8)
DQEVENT = ioc(2, "V", 89, 136)
SUBSCRIBE_EVENT = ioc(1, "V", 90, 32)
KEEP_FORMAT = 0x0098F900
VIEWERS_CHANGED = 0x08000000 + 0x08E00000 + 1
SEND_INITIAL = 1
CTL_ADD = ioc(1, "~", 1, 72)
CTL_REMOVE = ioc(1, "~", 2, 4)


def log(text):
    print(text, flush=True)


def run(*args):
    return subprocess.run(args, capture_output=True, text=True, timeout=5)


def writable_by_others(path):
    """The same question that Gaze asks: can anyone but root and the group write here?"""
    info = os.stat(path)
    if info.st_uid != 0 or info.st_mode & 0o002:
        return True
    try:
        acl = os.getxattr(path, "system.posix_acl_access")
    except OSError:
        return False
    entries = [struct.unpack_from("<HHI", acl, i) for i in range(4, len(acl), 8)]
    return any(tag in (0x02, 0x08) and rights & 2 for tag, rights, _ in entries)


class VirtualCamera:
    def __init__(self):
        self.remove()
        with open(CONTROL, "rb") as control:
            fcntl.ioctl(control, CTL_ADD, struct.pack(
                "ii32s4I4i", NUMBER, 0, LABEL, W, W, H, H, BUFFERS, 0, 0, 0))   # last 0: exclusive_caps
        run("udevadm", "settle", "--timeout=5", f"--exit-if-exists={NODE}")
        run("udevadm", "settle", "--timeout=5")
        self.protect()
        self.fd = os.open(NODE, os.O_RDWR | os.O_NONBLOCK)
        # quantization 1 = the full range 0-255; 0xFEEDCAFE says that this field is filled in
        fmt = struct.pack("I4x12I", OUTPUT, W, H, int.from_bytes(b"GREY", "little"), 1, W, W * H, 8,
                          0xFEEDCAFE, 0, 0, 1, 0)
        got = struct.unpack_from("I4x6I", fcntl.ioctl(self.fd, S_FMT, fmt.ljust(208, b"\0")))
        if got[1:4] != (W, H, int.from_bytes(b"GREY", "little")):
            raise RuntimeError(f"the virtual camera did not take the picture format: {got}")
        fcntl.ioctl(self.fd, S_PARM, struct.pack("5I", OUTPUT, 0, 0, 1, FPS).ljust(204, b"\0"))
        fcntl.ioctl(self.fd, S_CTRL, struct.pack("Ii", KEEP_FORMAT, 1))
        self.wipe()
        fcntl.ioctl(self.fd, SUBSCRIBE_EVENT, struct.pack("8I", VIEWERS_CHANGED, 0, SEND_INITIAL, 0, 0, 0, 0, 0))

    @staticmethod
    def protect():
        if writable_by_others(NODE):
            try:
                os.removexattr(NODE, "system.posix_acl_access")
            except OSError:
                pass
            os.chmod(NODE, 0o660)
        if writable_by_others(NODE):
            raise RuntimeError(f"{NODE} is writable by users, so it can't be trusted")

    @staticmethod
    def remove():
        try:
            with open(CONTROL, "rb") as control:
                fcntl.ioctl(control, CTL_REMOVE, NUMBER)
        except OSError as e:
            if e.errno != errno.ENODEV:
                raise

    def viewers(self):
        """True or False after a change, None without one."""
        watched = None
        while True:
            try:
                event = fcntl.ioctl(self.fd, DQEVENT, bytes(136))
            except OSError as e:
                if e.errno in (errno.ENOENT, errno.EAGAIN):
                    return watched
                raise
            if struct.unpack_from("I", event)[0] == VIEWERS_CHANGED:
                watched = struct.unpack_from("I", event, 8)[0] > 0

    def show(self, picture):
        os.write(self.fd, picture)

    def wipe(self):
        for _ in range(2 * BUFFERS):
            self.show(BLACK)


class Sensor:
    """The real camera and its light. Off again after close(), whatever happened."""

    def __init__(self):
        self.light = self.process = None
        self.buffer, self.filled = bytearray(STRIDE * H), 0
        self.started, self.frames, self.brightness = time.monotonic(), 0, 0.0
        try:
            entity = next((line.split(":", 1)[1].split("(")[0].strip() for line in run("media-ctl", "-p").stdout.splitlines()
                           if line.startswith("- entity") and "ov9234" in line), None)
            if not entity:
                raise RuntimeError("the IR sensor is missing. Is the driver from ir-camera-driver.sh loaded?")
            self.light = irled.LM3643()
            run("media-ctl", "-l", f'"{CSI}":1 -> "{CAPTURE}":0 [1]')
            run("media-ctl", "-V", f'"{entity}":0 [fmt:{FORMAT} field:none]')
            run("media-ctl", "-V", f'"{CSI}":0/0 [fmt:{FORMAT} field:none]')
            node = source_node()
            run("v4l2-ctl", "-d", node, f"--set-fmt-video=width={W},height={H},pixelformat=Y10 ")
            self.process = subprocess.Popen(["v4l2-ctl", "-d", node, "--stream-mmap=4", "--stream-to=-"],
                                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                            stderr=subprocess.DEVNULL, bufsize=0)
            os.set_blocking(self.process.stdout.fileno(), False)
        except BaseException:
            self.close()
            raise

    def fileno(self):
        return self.process.stdout.fileno()

    def read(self):
        """The next 8-bit picture, or None if it is not complete or not lit yet."""
        with memoryview(self.buffer) as view:
            count = self.process.stdout.readinto(view[self.filled:])
        if count == 0:
            raise RuntimeError("the sensor stopped. Is another program using the IR camera?")
        self.filled += count or 0
        if self.filled < len(self.buffer):
            return None
        self.filled = 0
        self.frames += 1
        if self.frames == 1:
            self.light.on()         # not earlier: the sensor needs about 0.7 s to start
        if self.frames <= UNLIT:
            return None
        if self.frames == UNLIT + 1:
            log(f"first lit picture after {time.monotonic() - self.started:.2f} s")
        raw = np.frombuffer(self.buffer, "<u2").reshape(H, STRIDE // 2)[:, :W] & 0x3FF
        picture = CURVE[raw]
        self.brightness = float(picture.mean())
        return picture.tobytes()

    def close(self):
        if self.light:
            try:
                self.light.off()
            finally:
                os.close(self.light.fd)
                self.light = None
        if self.process:
            self.process.kill()
            self.process.wait(2)
            self.process.stdout.close()
            self.process = None
            run("media-ctl", "-l", f'"{CSI}":1 -> "{CAPTURE}":0 [0]')


def source_node():
    node = run("media-ctl", "-e", CAPTURE).stdout.strip()
    if not node.startswith("/dev/video"):
        raise RuntimeError(f"no video device for {CAPTURE}")
    return node


def ready():
    with open(MARKER + ".new", "w") as f:
        os.fchmod(f.fileno(), 0o644)
        f.write(f"{source_node()}\n{NODE}\n")
    os.rename(MARKER + ".new", MARKER)
    if address := os.environ.get("NOTIFY_SOCKET"):
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as s:
            s.connect(address.replace("@", "\0", 1))
            s.send(b"READY=1")
    log(f"ready: {source_node()} -> {NODE}")


def serve(camera, quit_fd):
    sensor, watched, failures = None, False, 0
    poll = select.poll()
    poll.register(camera.fd, select.POLLPRI)
    poll.register(quit_fd, select.POLLIN)

    def stop(why):
        nonlocal sensor
        if sensor:
            used, sensor = sensor, None
            poll.unregister(used)
            used.close()
            log(f"off ({why}): {used.frames} pictures in {time.monotonic() - used.started:.1f} s, "
                f"last brightness {used.brightness:.0f} of 255")
        camera.wipe()

    try:
        while True:
            retry = watched and not sensor and failures < TRIES
            changed = {fd for fd, _ in poll.poll(200 if sensor else 300 if retry else None)}
            if quit_fd in changed:
                return

            if camera.fd in changed:
                now = camera.viewers()
                if now is not None and now != watched:
                    watched, failures = now, 0
                    if not watched:
                        stop("nobody is watching")

            if sensor:
                on = time.monotonic() - sensor.started
                try:
                    if sensor.fileno() in changed and (picture := sensor.read()):
                        camera.show(picture)
                    if not sensor.frames and on > FIRST_FRAME:
                        raise RuntimeError("the sensor sends no pictures")
                    if on > MAX_LIGHT:
                        failures = TRIES        # no new start for this viewer
                        stop("time limit")
                except RuntimeError as e:
                    failures += 1
                    stop(e)
            elif watched and failures < TRIES:
                try:
                    camera.protect()
                    sensor = Sensor()
                    poll.register(sensor, select.POLLIN)
                except (RuntimeError, OSError, subprocess.TimeoutExpired) as e:
                    failures += 1
                    log(f"the IR camera did not start ({failures} of {TRIES}): {e}")
    finally:
        stop("service stops")


def main():
    if "--clean" in sys.argv:
        try:
            irled.LM3643().off()
        finally:
            try:
                VirtualCamera.remove()
            except OSError as e:        # still open somewhere; it only shows black by now
                log(f"{NODE} was not removed: {e.strerror}")
        return
    # systemd's stop signal arrives as something to poll, so it can't interrupt the cleanup.
    quit_fd, quit_now = os.pipe()
    for s in (signal.SIGTERM, signal.SIGINT):
        signal.signal(s, lambda *_: os.write(quit_now, b"x"))
    camera = VirtualCamera()
    ready()
    serve(camera, quit_fd)


if __name__ == "__main__":
    main()
