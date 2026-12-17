"""Verify the Android live workload and summarize callback and submission costs."""
import json
import math
import sys
from pathlib import Path


def summary(ns):
    ordered = sorted(ns)
    return [round(ordered[math.ceil(len(ns) * q) - 1] / 1e6, 3) for q in (.5, .95, .99, 1)]


seen = set()
for line in Path(sys.argv[1]).read_text().splitlines():
    row = json.loads(line)
    key = (row["scene"], row["mode"], row["live"])
    samples = row.pop("samples")
    if key in seen or len(samples) != 256 or row["hardwareCanvas"] != (row["mode"] != 0):
        raise ValueError(f"duplicate or invalid trial {key}")
    seen.add(key)
    for tick, s in enumerate(samples):
        generation = 1 + (tick + 32) // 64 if row["live"] else 1
        offer = row["live"] and tick % 64 == 32
        if s[0] != tick or s[1] != generation or not 500 < s[2] <= 4096:
            raise ValueError(f"bad state at {key}, tick {tick}")
        if bool(s[9]) != offer or (s[5] > 0) != offer:
            raise ValueError(f"bad exchange at {key}, tick {tick}")
    intervals = [s[3] for s in samples[1:]]
    row["callbacksPerSecond"] = round(1e9 * len(intervals) / sum(intervals), 2)
    row["interval"] = summary(intervals)
    for i, name in enumerate(("dispatch", "exchange", "step", "canvas", "slot"), 4):
        values = [s[i] for s in samples if i != 5 or s[5]]
        row[name] = summary(values) if values else []
    print(json.dumps(row))
if seen != {(s, m, live) for s in range(2) for m in range(3) for live in (False, True)}:
    raise ValueError("expected all twelve cases")
