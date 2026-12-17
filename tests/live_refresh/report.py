"""Pair one browser sweep's results and check that all readback proofs agree."""
import json
import statistics
import sys
from pathlib import Path

root = Path(sys.argv[1])
pairs = []
proofs = {}
for path in sorted(root.glob("*-live.json")):
    live = json.loads(path.read_text())
    base = json.loads(path.with_name(path.name.replace("-live.json", "-base.json")).read_text())
    for row in (base, live):
        if len(row["raw"]["work"]) != 256 or row["mode"] != "semantic" and (
            len(row["raw"]["gpu"]) + row["invalid"] != 256 or row["invalid"]
        ):
            raise ValueError(f"missing or invalid timer results in {path}")
    if not live["live"] or base["live"] or len(live["proof"]) != 4 or base["proof"]:
        raise ValueError(f"expected baseline and four replacement proofs in {path}")
    if [e["tick"] for e in live["events"]] != [32, 96, 160, 224]:
        raise ValueError(f"bad update schedule in {path}")
    # GPU-only and hybrid draw the same stream behind the semantic controls.
    group = (live["scene"], live["width"], live["mode"] == "semantic")
    if proofs.setdefault(group, live["proof"]) != live["proof"]:
        raise ValueError(f"readback changed between matching runs in {path}")
    def cadence(case):
        ticks = case["raw"]["rAF"]
        return 1000 * len(ticks) / sum(ticks) if ticks and case["rate"] else None
    pairs.append({
        "case": path.stem[:-5],
        "base": base["updatesPerSecond"], "live": live["updatesPerSecond"],
        "baseRAF": cadence(base), "liveRAF": cadence(live),
        "baseLate": base["overBudget"], "liveLate": live["overBudget"],
        "work": live["workMs"], "gpu": live["gpuMs"],
        "activationMs": statistics.median(e["activationMs"] for e in live["events"]),
        "exchangeMs": statistics.median(e["exchangeMs"] for e in live["events"]),
    })
if not pairs:
    raise ValueError("no live results")
print(json.dumps(pairs, indent=2))
