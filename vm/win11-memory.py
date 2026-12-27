#!/usr/bin/env python3
"""Grow and shrink the win11 VM's memory on demand (virtio balloon).

Reads the free memory Windows reports and moves the VM between MIN and its
configured maximum. Runs as the user service win11-memory.service.
"""
import subprocess
import time

VM = "win11"
GB = 1024 * 1024            # KiB
MIN = 8 * GB                # smallest size
GROW_BELOW = 2 * GB         # Windows has less free than this: grow now
SHRINK_ABOVE = 5 * GB       # Windows has more free than this for a while: shrink
SHRINK_AFTER = 60           # seconds of plenty before each 1 GB step down
HOST_RESERVE = 3 * GB       # always leave this much for Ubuntu
NO_STATS_AFTER = 120        # no report from Windows: give it everything


class Policy:
    def __init__(self, maximum):
        self.max, self.plenty_since, self.last_report = maximum, None, None

    def decide(self, now, target, free, host_free):
        """Return the new size in KiB, or None to leave it alone."""
        if self.last_report is None:
            self.last_report = now
        room = max(0, host_free - HOST_RESERVE)
        if free is None:
            self.plenty_since = None
            if now - self.last_report < NO_STATS_AFTER or target >= self.max:
                return None
            return self._grow(target, self.max - target, room)
        self.last_report = now
        if free < GROW_BELOW:
            self.plenty_since = None
            return self._grow(target, 4 * GB if free < GB else 2 * GB, room)
        if free > SHRINK_ABOVE and target > MIN:
            if self.plenty_since is None:
                self.plenty_since = now
            elif now - self.plenty_since >= SHRINK_AFTER:
                self.plenty_since = now
                return max(MIN, target - GB)
            return None
        self.plenty_since = None
        return None

    def _grow(self, target, step, room):
        new = min(self.max, target + min(step, room))
        return new if new - target >= GB // 4 else None


def virsh(*args):
    r = subprocess.run(["virsh", "-c", "qemu:///system", *args],
                       capture_output=True, text=True, timeout=15,
                       env={"LC_ALL": "C", "PATH": "/usr/bin:/bin"})
    if r.returncode:
        raise RuntimeError(r.stderr.strip())
    return r.stdout


def running():
    # Looks at processes, so libvirt can stay asleep while the VM is off.
    return subprocess.run(["pgrep", "-f", f"^[^ ]*qemu-system.* guest={VM}[, ]"],
                          stdout=subprocess.DEVNULL).returncode == 0


def host_free():
    for line in open("/proc/meminfo"):
        if line.startswith("MemAvailable:"):
            return int(line.split()[1])


def stats():
    s = {k: int(v) for k, v in
         (line.split() for line in virsh("dommemstat", VM).splitlines() if line)}
    fresh = time.time() - s.get("last_update", 0) < 20
    return s["actual"], s.get("unused") if fresh else None


def maximum():
    for line in virsh("dominfo", VM).splitlines():
        if line.startswith("Max memory:"):
            return int(line.split()[2])


def main():
    policy = target = None
    while True:
        try:
            if not running():
                policy = target = None
                time.sleep(20)
                continue
            if policy is None:
                policy = Policy(maximum())
            actual, free = stats()
            if target is None or free is None:
                target = actual
            # Let the last change land before judging again, unless it stalled.
            if abs(actual - target) > GB // 4 and time.monotonic() - changed < 15:
                time.sleep(2)
                continue
            target = actual
            new = policy.decide(time.monotonic(), target, free, host_free())
            if new:
                virsh("setmem", VM, str(new), "--live")
                said = "no report" if free is None else f"{free / GB:.1f} GB free"
                print(f"{target / GB:.1f} -> {new / GB:.1f} GB (Windows: {said})", flush=True)
                target, changed = new, time.monotonic()
            time.sleep(2)
        except (RuntimeError, subprocess.TimeoutExpired, KeyError) as e:
            print(f"retrying: {e}", flush=True)
            policy = target = None
            time.sleep(10)


if __name__ == "__main__":
    main()
