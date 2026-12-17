"""Validate Win32 runs, summarize frame-clock timings and write JSON."""
import csv
import json
import math
import sys
from pathlib import Path


def percentile(rows, key, p):
    values = sorted(row[key] / 1000 for row in rows)
    return round(values[math.ceil(len(values) * p) - 1], 3)


def check(rows, change):
    if len(rows) != 256:
        raise ValueError("incomplete Win32 trial")
    for n, row in enumerate(rows):
        generation = 1 + (n + 32) // 64 if change else 1
        if (row["tick"] != n or row["generation"] != generation
                or row["offer"] != (change and n % 64 == 32)
                or not 501 <= row["count"] <= 4096
                or row["end_us"] - row["start_us"] != row["work_us"]):
            raise ValueError(f"invalid sample at {n}")


def collect(directory, widths=(1920,), remote=False):
    out = []
    for width in widths:
        out.extend(collect_width(directory, width, remote))
    return out


def collect_width(directory, width, remote):
    out = []
    for scene in range(2):
        for live in range(3 if remote else 2):
            reference = None
            for mode in range(3):
                path = directory / f"run-{width}-{scene}-{mode}-{live}.csv"
                with path.open(newline="") as source:
                    rows = [{k: int(v) for k, v in r.items()} for r in csv.DictReader(source)]
                check(rows, bool(live))
                if remote:
                    for row in rows:
                        if ((row["network_us"] > 0) != bool(row["offer"]) or
                                (row["launch_us"] > 0) != (live == 2 and row["tick"] % 64 == 0)):
                            raise ValueError(f"incorrect delivery accounting in {path}")
                counts = [row["count"] for row in rows]
                if reference is not None and counts != reference:
                    raise ValueError(f"inconsistent scene counts in {path}")
                reference = counts
                updates = [row for row in rows if row["offer"]]
                seconds = (rows[-1]["end_us"] - rows[0]["start_us"]) / 1e6
                out.append(dict(
                    scene=scene, mode=mode, live=bool(live), width=width, height=width * 9 // 16, ticks=256,
                    fps=round(len(rows) / seconds, 2), elapsed_s=round(seconds, 3),
                    work_p50_ms=percentile(rows, "work_us", .50),
                    work_p95_ms=percentile(rows, "work_us", .95),
                    work_p99_ms=percentile(rows, "work_us", .99),
                    work_over_120=sum(row["work_us"] * 120 > 1000000 for row in rows),
                    work_over_144=sum(row["work_us"] * 144 > 1000000 for row in rows),
                    interval_p50_ms=percentile(rows[1:], "interval_us", .50),
                    interval_p95_ms=percentile(rows[1:], "interval_us", .95),
                    delivery=("control", "blocking", "staged")[live],
                    remote=remote,
                    network_ms=[r["network_us"] / 1000 for r in updates] if remote else [],
                    launch_ms=[r["launch_us"] / 1000 for r in rows[::64]] if live == 2 else [],
                    swap_ms=[r["exchange_us"] / 1000 for r in updates],
                    swap_work_ms=[r["work_us"] / 1000 for r in updates],
                    count_min=min(counts), count_max=max(counts),
                ))
    return out


if __name__ == "__main__":
    directory = Path(sys.argv[1])
    remote = "--remote" in sys.argv[2:]
    summary = json.dumps(collect(directory, (2560, 3840) if remote else (1920,), remote), indent=2)
    (directory / "summary.json").write_text(summary + "\n")
    print(summary)
