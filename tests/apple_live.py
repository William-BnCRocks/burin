"""Audit one full Apple benchmark CSV and report offscreen service and slot deadlines."""

import csv
import math
import sys
from collections import defaultdict


def require(condition, message):
    if not condition:
        raise SystemExit(str(message))


def percentiles(values):
    ordered = sorted(values)
    return [round(ordered[math.ceil(p * len(values)) - 1] / 1e6, 4) for p in (.5, .95, .99)]


def check(path, peer_log=None):
    groups = defaultdict(list)
    with open(path, newline="") as src:
        for raw in csv.DictReader(src):
            row = {key: int(value) for key, value in raw.items()}
            key = tuple(row[k] for k in ("width", "height", "scene", "tier", "hz", "live"))
            groups[key].append(row)
    sizes = {k[:2] for k in groups}
    require(sizes and len(groups) == 36 * len(sizes), "incomplete trial matrix")
    if peer_log:
        with open(peer_log) as stream:
            evidence = stream.read().splitlines()
        require(evidence == ["verified four acks"] * (len(groups) // 2), "unverified peer ACKs")
    writer = csv.writer(sys.stdout)
    writer.writerow("width height scene tier hz live fps slot_miss work_miss p50_ms p95_ms p99_ms gpu50_ms gpu95_ms gpu99_ms".split())
    updates = []
    for key, rows in sorted(groups.items()):
        w, h, scene, tier, hz, live = key
        require(scene in (0, 1) and tier in (0, 1, 2) and hz in (0, 120, 144) and live in (0, 1), key)
        require(len(rows) == 256, key)
        work = []
        late = 0
        for i, row in enumerate(rows):
            require(row["tick"] == i and row["calls"] == i + 1 and 0 < row["count"] <= 4096, (key, i))
            require(row["offer"] == (live and i % 64 == 32), (key, i))
            require(row["generation"] == 1 + live * ((i + 32) // 64), (key, i))
            require(row["start"] <= row["updated"] <= row["stepped"] <= row["drawn"] <= row["wall"], (key, i))
            if hz:
                require(row["due"] == i * 10**9 // hz, (key, i))
                late += row["drawn"] * hz > (i + 1) * 10**9
            if row["offer"]:
                updates.append(row["updated"] - row["start"])
            work.append(row["drawn"] - row["start"])
        # Compare the same geometry across modes and the same presentation
        # across rates. The first live change must be visible in sampled pixels.
        reference = groups[(w, h, scene, tier, 0, live)]
        require([r["sample"] for r in rows] == [r["sample"] for r in reference], f"pixel drift {key}")
        geometry = groups[(w, h, scene, 0, 0, live)]
        require([r["count"] for r in rows] == [r["count"] for r in geometry], f"instance drift {key}")
        if live:
            base = groups[(w, h, scene, tier, hz, 0)]
            require(rows[31]["sample"] == base[31]["sample"], f"baseline drift {key}")
            require(rows[32]["sample"] != base[32]["sample"], f"no visible update {key}")
        writer.writerow([*key, round(256e9 / rows[-1]["wall"], 2), late if hz else "",
                         sum(t * hz > 10**9 for t in work) if hz else "",
                         *percentiles(work), *percentiles([r["gpu"] for r in rows])])
    print(f"{len(groups)} trials, {len(updates)} exchanges, p50/95/99 ms {percentiles(updates)}", file=sys.stderr)


if __name__ == "__main__":
    require(len(sys.argv) in (2, 3), "usage: apple_live.py raw.csv [peer-only.log]")
    check(*sys.argv[1:])
