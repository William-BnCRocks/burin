"""Check compare.py on synthetic 1440p/2160p results. Needs no browser or GPU."""
import json
import subprocess
import sys
import tempfile
from pathlib import Path

COMPARE = Path(__file__).with_name("compare.py")


def row(width, rate, prestage, raf):
    events = [dict(tick=t, selection=0, exchangeMs=1, activationMs=1, prepareMs=1, waitMs=0)
              for t in (32, 96, 160, 224)]
    return dict(width=width, rate=rate, mode="gpu", scene=0, live=True, prestage=prestage,
                renderer="Synthetic GPU", records=1000, proof=[[1, 2]] * 4, events=events,
                overBudget=0, invalid=0, raw=dict(late=[1] * 256, gpu=[1] * 256, rAF=raf))


def run(raf_hz, headed=True, raf=None, mismatch=False):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "manifest.json").write_text(json.dumps(dict(headed=headed, hashes={})))
        for width in (2560, 3840):
            for rate in (120, 144):
                intervals = raf if raf is not None else [1000 / raf_hz] * 200
                for variant in ("live", "prestage"):
                    data = row(width, rate, variant == "prestage", intervals)
                    if mismatch and variant == "live":
                        data["rate"] = 60
                    (root / f"{width}-0-gpu-{rate}-{variant}.json").write_text(json.dumps(data))
        return subprocess.run([sys.executable, "-B", str(COMPARE), tmp], capture_output=True, text=True)


def main():
    full = run(144)
    assert full.returncode == 0, full.stderr
    result = json.loads(full.stdout)
    assert result["presentation"] == dict(measured=False, headed=True, renderers=["Synthetic GPU"])
    assert result["all"]["blocking"]["minCallbackRatio"] == 1
    assert result["all"]["prestage"]["rafSamples"] == 800
    assert result["width:3840"]["blocking"]["ticks"] == 512

    # A 60 Hz display cannot show every 120 or 144 Hz tick, even with no late submissions.
    slow = json.loads(run(60, headed=False).stdout)
    assert slow["presentation"]["headed"] is False
    for key in ("rate:120", "rate:144"):
        assert slow[key]["blocking"]["late"] == 0
        assert slow[key]["blocking"]["minCallbackRatio"] == round(60 / int(key.split(":")[1]), 5)
    # 120 Hz callbacks satisfy only the 120 Hz trials.
    mid = json.loads(run(120).stdout)
    assert mid["rate:120"]["prestage"]["minCallbackRatio"] == 1
    assert mid["rate:144"]["prestage"]["minCallbackRatio"] == round(120 / 144, 5)

    for raf in ([], [0, 0], [-1, 12], [float("nan")]):
        missing = run(0, raf=raf)
        assert missing.returncode and "missing display callbacks" in missing.stderr, missing.stderr
    mismatch = run(120, mismatch=True)
    assert mismatch.returncode and "different workloads" in mismatch.stderr
    print("compare offline checks passed")


if __name__ == "__main__":
    main()
