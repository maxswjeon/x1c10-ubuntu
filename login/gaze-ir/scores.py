"""Sums up Gaze's debug log (journalctl -o short-unix) as one line per face test."""
import re
import sys

tests = []
for line in sys.stdin:
    line = re.sub(r"\x1b\[[0-9;]*m", "", line)
    if not (stamp := re.match(r"[0-9.]+", line)):
        continue
    now = float(stamp[0])
    if "VerifyStart: sensing faces" in line:
        tests.append({"start": now, "end": now, "scores": [], "motion": 0.0, "passed": False, "match": None})
    elif tests:
        test = tests[-1]
        if "Released daemon" in line:
            test["end"] = now
        elif found := re.search(r"Liveness checked \(IR\): scores=\[(.*?)\], motion=.*?motion_ratio: ([0-9.eE-]+).*overall=(\w+)", line):
            test["scores"] = [float(x) for x in found[1].split(",") if x.strip()]
            test["motion"], test["passed"] = float(found[2]), found[3] == "true"

print("test  result  seconds  pictures  live score: average, lowest (needs 0.50)  eye movement (needs 0.020)")
for number, test in enumerate(tests, 1):
    scores = test["scores"]
    result = "ok" if test["passed"] else "FAILED"
    score = f"{sum(scores) / len(scores):.2f}  {min(scores):.2f}" if scores else "your face was not matched"
    print(f"{number:4}  {result:6}  {test['end'] - test['start']:7.1f}  {len(scores):8}  {score:44}  {test['motion']:.3f}")
passed = [t["end"] - t["start"] for t in tests if t["passed"]]
if passed:
    print(f"{len(passed)} of {len(tests)} passed, {sorted(passed)[len(passed) // 2]:.1f} s in the middle")
