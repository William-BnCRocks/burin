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
            row.setdefault("delivery", row["live"])
            row.setdefault("launched", row["start"])
            key = tuple(row[k] for k in ("width", "height", "scene", "tier", "hz", "delivery"))
            groups[key].append(row)
    sizes = {k[:2] for k in groups}
    remote = any(key[-1] == 2 for key in groups)
    rates = (120, 144) if remote else (0, 120, 144)
    deliveries = (0, 1, 2) if remote else (0, 1)
    require(sizes and set(groups) == {(w, h, s, t, hz, lane) for w, h in sizes for s in range(2)
                                     for t in range(3) for hz in rates for lane in deliveries},
            "incomplete trial matrix")
    if remote:
        require({(2560, 1440), (3840, 2160)} <= sizes, "missing remote target size")
    if peer_log:
        with open(peer_log) as stream:
            evidence = stream.read().splitlines()
        require(evidence == ["verified four acks"] * sum(k[-1] != 0 for k in groups), "unverified peer ACKs")
    writer = csv.writer(sys.stdout)
    writer.writerow(("width height scene tier hz delivery fps slot_miss work_miss p50_ms p95_ms p99_ms "
                     "gpu50_ms gpu95_ms gpu99_ms late_offers exchange50_ms exchange95_ms launch95_ms "
                     "transfer95_ms not_ready").split())
    updates = defaultdict(list)
    for key, rows in sorted(groups.items()):
        w, h, scene, tier, hz, delivery = key
        live = int(delivery != 0)
        offers = []
        launches = []
        late_offers = 0
        transfers = []
        not_ready = 0
        require(scene in (0, 1) and tier in (0, 1, 2) and hz in (0, 120, 144) and live in (0, 1), key)
        require(len(rows) == 256, key)
        work = []
        late = 0
        for i, row in enumerate(rows):
            require(row["tick"] == i and row["calls"] == i + 1 and 0 < row["count"] <= 4096, (key, i))
            require(row["offer"] == (live and i % 64 == 32), (key, i))
            require(row["generation"] == 1 + live * ((i + 32) // 64), (key, i))
            require(row["live"] == live, (key, i))
            require(row["start"] <= row["launched"] <= row["updated"] <= row["stepped"] <= row["drawn"] <= row["wall"], (key, i))
            if hz:
                require(row["due"] == i * 10**9 // hz, (key, i))
                late += row["drawn"] * hz > (i + 1) * 10**9
            waited = row.get("waited", 0)
            require(waited in (0, 1) and (not waited or (delivery == 2 and row["offer"])), (key, i))
            if remote:
                require((row["transfer"] > 0) == bool(row["offer"]), (key, i))
            if row["offer"]:
                offers.append(row["updated"] - row["launched"])
                if "transfer" in row:
                    transfers.append(row["transfer"])
                not_ready += waited
                late_offers += bool(waited or row["drawn"] * hz > (i + 1) * 10**9)
            if delivery == 2 and i % 64 == 0:
                launches.append(row["launched"] - row["start"])
            work.append(row["drawn"] - row["start"])
        if live:
            updates[delivery].extend(offers)
        # Compare the same geometry across modes and the same presentation
        # across rates. The first live change must be visible in sampled pixels.
        reference = groups[(w, h, scene, tier, rates[0], live)]
        require([r["sample"] for r in rows] == [r["sample"] for r in reference], f"pixel drift {key}")
        geometry = groups[(w, h, scene, 0, rates[0], live)]
        require([r["count"] for r in rows] == [r["count"] for r in geometry], f"instance drift {key}")
        if live:
            base = groups[(w, h, scene, tier, hz, 0)]
            require(rows[31]["sample"] == base[31]["sample"], f"baseline drift {key}")
            require(rows[32]["sample"] != base[32]["sample"], f"no visible update {key}")
        writer.writerow([*key, round(256e9 / rows[-1]["wall"], 2), late if hz else "",
                         sum(t * hz > 10**9 for t in work) if hz else "",
                         *percentiles(work), *percentiles([r["gpu"] for r in rows]), late_offers,
                         *(percentiles(offers)[:2] if offers else ["", ""]),
                         percentiles(launches)[1] if launches else "",
                         percentiles(transfers)[1] if transfers else "", not_ready])
    print(f"{len(groups)} trials", file=sys.stderr)
    for delivery, values in updates.items():
        print(f"delivery {delivery}: {len(values)} exchanges, p50/95/99 ms {percentiles(values)}", file=sys.stderr)


if __name__ == "__main__":
    require(len(sys.argv) in (2, 3), "usage: apple_live.py raw.csv [peer-only.log]")
    check(*sys.argv[1:])
