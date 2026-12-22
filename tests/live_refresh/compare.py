"""Aggregate --prestage browser runs without conflating display and tick rates."""
import json
import math
from pathlib import Path
import sys


def summarize(rows):
    changes = [event for r in rows for event in r["events"]]
    intervals = [t for r in rows for t in r["raw"]["rAF"]]

    def p95(key):
        values = sorted(e[key] for e in changes)
        return round(values[math.ceil(.95 * len(values)) - 1], 4)

    extra = {}
    if rows[0].get("remote"):
        def p95_case(key):
            values = sorted(row[key] for row in rows)
            return round(values[math.ceil(.95 * len(values)) - 1], 4)
        extra = dict(primeP95ms=p95_case("primeMs"), startupP95ms=p95_case("startupMs"),
                     receiptDrainP95ms=p95_case("receiptDrainMs"), verifyP95ms=p95("verifyMs"),
                     compileP95ms=p95("compileMs"), arrivalP95ms=p95("arrivalMs"),
                     moduleBytes=sum(e["byteLength"] for e in changes))
    return dict(
        **extra, ticks=256 * len(rows), swaps=len(changes),
        late=sum(r["overBudget"] for r in rows),
        lateSwaps=sum(r["raw"]["late"][e["tick"]] > 1000 / r["rate"]
                      for r in rows for e in r["events"]),
        rafHz=round(1000 * len(intervals) / sum(intervals), 3), rafSamples=len(intervals),
        # Compare against each requested rate before aggregating mixed trials.
        minCallbackRatio=round(min(1000 * len(r["raw"]["rAF"]) / sum(r["raw"]["rAF"]) / r["rate"]
                                   for r in rows), 5),
        boundaryP95ms=p95("exchangeMs"), activateP95ms=p95("activationMs"),
        prepareP95ms=p95("prepareMs"), waitP95ms=p95("waitMs"),
    )


root = Path(sys.argv[1])
rows = []
manifest = json.loads((root / "manifest.json").read_text())
pins = manifest.get("pins")
if pins and any(f"/live-{n}.wasm" in manifest["hashes"] for n in range(2, 6)):
    raise ValueError("client contains replacement assets")
for staged in sorted(root.glob("*-prestage.json")):
    pair = [json.loads(p.read_text()) for p in (
        staged.with_name(staged.name.replace("prestage", "live")), staged)]
    if any(pair[0].get(k) != pair[1].get(k) for k in ("width", "height", "rate", "scene", "mode", "renderer")):
        raise ValueError(f"different workloads at {staged}")
    if pair[0]["proof"] != pair[1]["proof"] or pair[0]["records"] != pair[1]["records"]:
        raise ValueError(f"projection mismatch at {staged}")
    for i, row in enumerate(pair):
        if not math.isfinite(row["rate"]) or row["rate"] <= 0 or not row["live"] or row["prestage"] != bool(i):
            raise ValueError("expected paired paced live runs")
        if [e["tick"] for e in row["events"]] != [32, 96, 160, 224] or len(row["raw"]["late"]) != 256:
            raise ValueError("bad update schedule")
        if bool(pins) != row.get("remote", False):
            raise ValueError("mixed delivery modes")
        if pins and ([e["digest"] for e in row["events"]] != pins or
                     not all(0 < e["byteLength"] <= 65536 for e in row["events"])):
            raise ValueError("unexpected delivered modules")
        if row["mode"] != "semantic" and (row["invalid"] or len(row["raw"]["gpu"]) != 256):
            raise ValueError("incomplete GPU timing")
        if not row["raw"]["rAF"] or any(not math.isfinite(t) or t <= 0 for t in row["raw"]["rAF"]):
            raise ValueError("missing display callbacks")
    rows.extend(pair)
if not rows:
    raise ValueError("no paired prestage trials")


def compare(group):
    return {name: summarize([r for r in group if r["prestage"] == flag])
            for name, flag in (("blocking", False), ("prestage", True))}


result = {"all": compare(rows)}
# Late counts and GPU queries end at submission or draw completion. Nothing
# here observes physical presentation, and headless callbacks have no display.
result["presentation"] = dict(measured=False, headed=manifest.get("headed"),
                              renderers=sorted({r["renderer"] for r in rows if r.get("renderer")}))
for field in ("width", "rate", "mode", "scene"):
    for value in sorted({r[field] for r in rows}):
        result[f"{field}:{value}"] = compare([r for r in rows if r[field] == value])
print(json.dumps(result, indent=2))
