#!/usr/bin/python3 -I
# Called by PAM for sudo (sudo.sh), for the system password window that 1Password
# uses, polkit (ir-face.sh window), and for the login screen (login-screen.sh).
# Waits for the face and the fingerprint at the same time; the first match wins.
# Exit 0 = matched. Any other exit: PAM goes on and asks for the password.
#
# A face needs Enter as well, like the OK button of Windows Hello: a camera sees
# you even when you did not mean to approve anything. A finger is given on purpose,
# so it needs no Enter. Ctrl+C skips to the password.
# The face is used only for sudo typed in a terminal window and for the password
# window that GNOME itself shows, so programs in the background (AI agents, for
# example) can't use it.
#
# At the login screen you have just picked your name, so a face needs no Enter there.
# At the lock screen this does nothing: face-unlock looks for the face there.
#
# In the password window PAM calls this twice. The first call waits for the face
# or a finger. After a face match, PAM shows the password field, and the second
# call (--confirm) gets what was typed there: just Enter confirms the face.
import os
import pwd
import re
import select
import signal
import subprocess
import sys
import syslog
import termios
import time

LIMIT = 30          # seconds for both together
LIMIT_WINDOW = 10   # the same in the password window, which has no key to skip
LIMIT_LOGIN = 600   # the same at the login screen: only the finger after LIMIT seconds
CONFIRM = 15        # seconds to press Enter after the face matched
FINGER_TRIES = 3    # wrong fingers before only the face is left
CONFIRM_TEXT = "Face recognized. Press Enter to confirm."   # the GNOME extension looks for this
FACE = "/usr/local/libexec/x1c11-ir/face-check"     # the ir-camera project's service or Gaze
FINGER = "/usr/bin/fprintd-verify"
GNOME = "/usr/bin/gnome-shell"
HELPER = r"^0::/system\.slice(?:/[^/]+\.slice)?"
STATE = "/tmp/face-recognized"      # /tmp is private to the polkit helper service
TERMINAL = re.compile(r"/(ptyxis|vte)-spawn-[0-9a-f-]+\.scope$")


def cgroup_of(pid):
    with open(f"/proc/{pid}/cgroup") as f:
        return f.read().strip()


def caller(pid):
    """(may use biometrics, may use the face, runs in the foreground) for the sudo process."""
    with open(f"/proc/{pid}/environ", "rb") as f:
        names = {v.split(b"=", 1)[0] for v in f.read().split(b"\0")}
    cgroup = cgroup_of(pid)
    with open(f"/proc/{pid}/stat") as f:
        stat = f.read().rsplit(")", 1)[1].split()   # state ppid pgrp session tty tpgid
    local = not names & {b"SSH_CONNECTION", b"SSH_TTY", b"SSH_CLIENT"}
    return local, bool(TERMINAL.search(cgroup)), stat[2] == stat[5]


class Tty:
    """The user's terminal: messages, no echo, and the keys that skip."""

    def __init__(self, path):
        self.fd = os.open(path, os.O_RDWR | os.O_NOCTTY | os.O_NOFOLLOW)
        self.old = termios.tcgetattr(self.fd)
        new = termios.tcgetattr(self.fd)
        # Ctrl+C arrives as a key, so it skips to the password instead of ending sudo.
        new[3] &= ~(termios.ECHO | termios.ICANON | termios.ISIG)
        new[6][termios.VMIN], new[6][termios.VTIME] = 0, 0
        termios.tcsetattr(self.fd, termios.TCSANOW, new)

    def say(self, text):
        os.write(self.fd, text.encode() + b"\r\n")

    def key(self):
        data = os.read(self.fd, 256)
        if re.search(rb"[\x03\x04]", data):
            return "skip"
        return "enter" if re.search(rb"[\r\n]", data) else None

    def forget_keys(self):
        termios.tcflush(self.fd, termios.TCIFLUSH)

    def close(self):
        termios.tcsetattr(self.fd, termios.TCSAFLUSH, self.old)     # drops keys typed too early
        os.close(self.fd)


def start(args, **env):
    return subprocess.Popen(args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, env={"PATH": "/usr/bin:/bin", "LC_ALL": "C", **env})


def wait_for_match(user, use_face, tty, say, parent, limit, face_limit=None):
    """"face", "finger", or why not. With a tty, a face also needs Enter there."""
    face_env = {"PAM_TYPE": "auth", "PAM_USER": user, "PAM_SERVICE": os.environ["PAM_SERVICE"]}
    face = finger = None
    face_at = finger_at = 0.0       # when to start the next try
    misses = 0
    recognized = False              # the face matched, Enter is still missing
    end = time.monotonic() + limit
    face_end = time.monotonic() + (face_limit or limit)
    try:
        while (now := time.monotonic()) < end and os.getppid() == parent:
            use_face = use_face and (now < face_end or recognized or face is not None)
            if face is None and use_face and not recognized and now >= face_at:
                face, face_at = start([FACE], **face_env), now + 1
            if finger is None and misses < FINGER_TRIES and now >= finger_at:
                finger, finger_at = start([FINGER, "-f", "any", user]), now + 1
            if not use_face and misses >= FINGER_TRIES:
                return "no match"

            ready = select.select([tty.fd] if tty else [], [], [], 0.1)[0]
            key = tty.key() if ready else None
            if key == "skip":
                return "skipped"
            if key == "enter" and recognized:
                return "face"

            if face is not None and (code := face.poll()) is not None:
                face = None
                if code == 0 and not tty:
                    return "face"
                if code == 0:
                    recognized, end = True, time.monotonic() + CONFIRM
                    tty.forget_keys()       # an Enter from before this moment doesn't count
                    say(CONFIRM_TEXT)
            if finger is not None and (code := finger.poll()) is not None:
                if code == 0:
                    return "finger"
                missed = b"verify-no-match" in finger.stdout.read()     # else: reader busy, just retry
                finger, misses = None, misses + missed
                if missed:
                    say("Fingerprint not recognized."
                        + ("" if misses < FINGER_TRIES else " No more fingerprint tries."))
        return "timeout"
    finally:
        for child in (face, finger):
            if child is not None and child.poll() is None:
                child.kill()
                child.wait()


def log(text):
    syslog.openlog("face-or-finger", 0, syslog.LOG_AUTHPRIV)
    syslog.syslog(syslog.LOG_INFO, text)


def sudo(user, parent):
    local, use_face, foreground = caller(parent)
    if not local:
        return 1
    path, tty = os.environ.get("PAM_TTY", ""), None
    if foreground and re.fullmatch(r"/dev/(pts/\d+|tty\d+)", path):
        tty = Tty(path)
    use_face = use_face and tty is not None     # nowhere to press Enter otherwise
    say = tty.say if tty else lambda text: None
    try:
        say(("Look at the camera or touch the fingerprint reader." if use_face
             else "Touch the fingerprint reader.") + " Ctrl+C: use the password.")
        result = wait_for_match(user, use_face, tty, say, parent, LIMIT)
        if result == "finger":
            say("Fingerprint recognized.")
    finally:
        if tty:
            tty.close()
    log(f"sudo for {user}: {result}{'' if use_face else ' (face not used here)'}")
    return 0 if result in ("face", "finger") else 1


def shown_by_gnome(helper, user):
    """True if the password window belongs to this user's GNOME Shell.

    Any program can ask polkit with a window of its own, or with none. systemd names
    the helper service after the process that connected: number-cookie-pid_pidfdid-uid.
    Only the system can put a service in system.slice, so that part can't be faked.
    """
    name = re.search(HELPER + r"/polkit-agent-helper@\d+-\d+-(\d+)_(\d+)-(\d+)\.service$", cgroup_of(helper))
    if not name or int(name[3]) != pwd.getpwnam(user).pw_uid:
        return False
    try:
        pid, fd = int(name[1]), os.pidfd_open(int(name[1]))
        try:
            return (os.fstat(fd).st_ino == int(name[2])         # still the same process
                    and os.readlink(f"/proc/{pid}/exe") == GNOME
                    and re.search(r"/org\.gnome\.Shell@[^/]*\.service$", cgroup_of(pid)) is not None)
        finally:
            os.close(fd)
    except OSError:
        return False


def identity(pid):
    """Text that only this one process has, even if its number is used again."""
    with open(f"/proc/{pid}/stat") as f:
        return f"{pid} {f.read().rsplit(')', 1)[1].split()[19]}"


def window(user, parent):
    use_face = shown_by_gnome(parent, user)

    def say(text):
        print(text, flush=True)     # pam_exec shows each line in the window

    say("Look at the camera or touch the fingerprint reader." if use_face else "Touch the fingerprint reader.")
    result = wait_for_match(user, use_face, None, say, parent, LIMIT_WINDOW)
    log(f"polkit-1 for {user}: {result}{'' if use_face else ' (face not used here)'}")
    if result == "finger":
        return 0
    if result == "face":
        with open(os.open(STATE, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600), "w") as f:
            f.write(identity(parent))
        say(CONFIRM_TEXT)
    else:
        say("Type your password.")
    return 1        # PAM goes on to the password field


def confirm(user, parent):
    typed = sys.stdin.buffer.read(4096).rstrip(b"\0")
    try:
        with open(os.open(STATE, os.O_RDONLY | os.O_NOFOLLOW)) as f:
            info = os.fstat(f.fileno())
            seen = info.st_uid == os.geteuid() and time.time() - info.st_mtime < 60 and f.read() == identity(parent)
        os.unlink(STATE)
    except OSError:
        return 1
    # "y" is for when the GNOME extension is missing: GNOME ignores Enter in an empty field.
    if not seen or typed not in (b"", b"y"):
        return 1
    log(f"polkit-1 for {user}: face confirmed")
    return 0


def has_desktop(user):
    """True if the user is logged in to a desktop, so GDM is only unlocking the screen."""
    def show(*args):
        return subprocess.run(["/usr/bin/loginctl", *args], capture_output=True, text=True).stdout

    sessions = show("show-user", user, "-p", "Sessions", "--value").split()
    for s in sessions:
        about = dict(line.split("=", 1) for line in show("show-session", s).splitlines() if "=" in line)
        if about.get("Type") in ("wayland", "x11") and about.get("State") != "closing":
            return True
    return False


def login(user, parent):
    if has_desktop(user):
        return 1
    # The login screen shows its own hint whenever a line comes from here.
    print("Look at the camera or touch the fingerprint reader.", flush=True)
    result = wait_for_match(user, True, None, lambda text: print(text, flush=True), parent, LIMIT_LOGIN, LIMIT)
    log(f"login for {user}: {result}")
    return 0 if result in ("face", "finger") else 1


def main():
    user, service = os.environ.get("PAM_USER", ""), os.environ.get("PAM_SERVICE", "")
    if os.environ.get("PAM_TYPE") != "auth" or not re.fullmatch(r"[a-z_][a-z0-9_-]*", user):
        return 1
    for s in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(s, lambda *_: sys.exit(1))    # runs the cleanup in finally
    parent = os.getppid()
    if service in ("sudo", "sudo-i"):
        return sudo(user, parent)
    if service == "polkit-1":
        return confirm(user, parent) if "--confirm" in sys.argv else window(user, parent)
    if service == "gdm-fingerprint":
        return login(user, parent)
    return 1


if __name__ == "__main__":
    sys.exit(main())
