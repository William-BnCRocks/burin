"""Draw a fresh Zig parity fixture and check both the readback and a negative control."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import subprocess
import tempfile


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def gles3(fixture, binary, mode):
    # The WebGL2 literals are byte-for-byte the GLSL ES generated for Android.
    # tests/web_parity.mjs checks this against Zig's exported shader strings.
    lines = Path("hosts/web/burin_dom.mjs").read_text(encoding="utf8").splitlines()
    for stage in ("vertex", "fragment"):
        prefix = f"export const WEBGL2_UBER_{stage.upper()}_GLSL = "
        line, = [s for s in lines if s.startswith(prefix)]
        code = json.loads(line[len(prefix):].removesuffix(";"))
        (fixture / f"{stage}.glsl").write_bytes(code.encode())
    subprocess.run(["cc", "-std=c11", "-Wall", "-Wextra", "-Werror",
                    "tests/gles3_parity.c", "-lEGL", "-lGLESv2", "-o", binary], check=True)
    env = os.environ.copy()
    if platform.system() == "Darwin" and env.get("BURIN_ANGLE_DIR"):
        env["DYLD_LIBRARY_PATH"] = env["BURIN_ANGLE_DIR"]
    return subprocess.run([binary, *mode], cwd=fixture, capture_output=True, text=True, env=env)


def record_budget(proc, evidence):
    # Every multiply-* line reports the same metrics against the continuous reference.
    for line in proc.stdout.splitlines():
        label, sep, rest = line.partition(": PASS=")
        if sep and label.startswith("multiply-"):
            fields = dict(pair.split("=", 1) for pair in ("PASS=" + rest).split())
            evidence.setdefault("multiply", {})[label] = {
                key: (value == "true" if key == "PASS" else float(value) if key == "mae" else int(value))
                for key, value in fields.items()}


def record_comparison(proc, evidence, expected):
    lines = [line for line in proc.stdout.splitlines() if line.startswith("metal-parity: PASS=")]
    if len(lines) != 1:
        raise RuntimeError(f"Missing or ambiguous comparator result: {proc.stdout}")
    fields = dict(pair.split("=", 1) for pair in lines[0].split()[1:])
    if fields["PASS"] not in ("true", "false"):
        raise RuntimeError(f"Invalid comparator result: {lines[0]}")
    actual = fields["PASS"] == "true"
    metrics = {"passed": actual, "pixels": int(fields["pixels"]),
               "mismatched": int(fields["mismatched"]), "max_delta": int(fields["max_delta"]),
               "mae": float(fields["mae"])}
    # Preserve the measured result in the failure report before enforcing the contract.
    evidence["parity" if expected else "negative_control"] = metrics
    if (actual != expected or metrics["pixels"] != 15360 or (proc.returncode == 0) != actual
            or (not expected and (metrics["mismatched"] != 160 or "MetalParityFailed" not in proc.stdout))):
        raise RuntimeError(f"Unexpected comparator result: {proc.stdout}")


def record_device(proc, evidence):
    # Preserve any identity printed before a renderer failure, then enforce its exit status.
    device = dict(line.split("=", 1) for line in proc.stdout.splitlines() if "=" in line)
    if device:
        evidence["device"] = device
    name = device.get("renderer", "").strip().lower()
    if name:
        if any(s in name for s in ("swiftshader", "llvmpipe", "softpipe", "software", "swrast", "warp")):
            evidence["device_class"] = "software"
        elif any(s in name for s in ("virtual", "vmware", "virgl")):
            evidence["device_class"] = "virtual"
        else:
            evidence["device_class"] = "device"
    proc.check_returncode()
    if not name:
        raise RuntimeError(f"Missing renderer identity: {proc.stdout}")


def run(args, fixture, evidence):
    # The existing Zig comparator is named --compare-metal but accepts either
    # backend's top-down RGBA8 data, validating the oracle and inputs anew.
    oracle = [args.oracle.resolve()] if args.oracle else [
        "zig", "build", "shader-parity", "-Dsluice=false", "-j2", "--"]
    multiply = args.fixture == "multiply"
    # The multiply fixture is checked against a premultiplied continuous reference
    # with a budget of 1 LSB per blend operation that touched each pixel.
    suffix = "multiply" if multiply else "metal"
    mode = ["--multiply"] if multiply else []
    expected = fixture / ("reference.rgba" if multiply else "cpu.rgba")
    exported = subprocess.run([*oracle, f"--export-{suffix}", fixture],
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    print(exported.stdout, flush=True)
    exported.check_returncode()
    record_budget(exported, evidence)
    evidence["inputs_sha256"] = (fixture / "inputs.sha256").read_bytes().hex()
    evidence["cpu_sha256"] = digest(fixture / "cpu.rgba")
    if multiply:
        evidence["reference_sha256"] = digest(expected)
    pixels = args.output / (f"{args.api}-multiply.rgba" if multiply else f"{args.api}.rgba")
    if args.api == "metal":
        renderer = subprocess.run(["sh", "tests/metal_parity.sh", fixture, pixels, *mode],
                                  capture_output=True, text=True)
        if renderer.returncode == 77 and renderer.stderr.strip() == "metal-parity: no Metal device":
            evidence.update(status="no_device", device_class="absent")
            if args.allow_missing_metal:
                print("::warning::No Metal device. Metal pixel parity was not measured.")
                return
    else:
        renderer = gles3(fixture, fixture.parent / "gles3", mode)
        evidence["glsl_sha256"] = {p.name: digest(p) for p in fixture.glob("*.glsl")}
    print(renderer.stdout, renderer.stderr, flush=True)
    record_device(renderer, evidence)
    if args.api == "gles3":
        pixels.write_bytes((fixture / "gles3.rgba").read_bytes())
    evidence["readback_sha256"] = digest(pixels)

    def compare(path, passing):
        proc = subprocess.run([*oracle, f"--compare-{suffix}", fixture, path],
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        if passing:
            print(proc.stdout, flush=True)
            record_budget(proc, evidence)
        record_comparison(proc, evidence, passing)

    compare(pixels, True)
    # Start with the expected image so tolerated GPU differences cannot change
    # the control count. Invert alpha on the first scanline only. 160 bad pixels exceed the
    # shared 0.5% tolerance and every per-pixel multiply budget. Require pixel rejection,
    # not an arbitrary error.
    changed = bytearray(expected.read_bytes())
    for i in range(3, 160 * 4, 4):
        changed[i] ^= 255
    negative = fixture.parent / "wrong-alpha.rgba"
    negative.write_bytes(changed)
    compare(negative, False)
    evidence["status"] = "passed"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("api", choices=("metal", "gles3"))
    parser.add_argument("output", type=Path, help="new evidence directory")
    parser.add_argument("--oracle", type=Path, help="prebuilt burin-shader-parity executable")
    parser.add_argument("--allow-missing-metal", action="store_true")
    parser.add_argument("--fixture", choices=("normal", "multiply"), default="normal")
    args = parser.parse_args()
    args.output.mkdir(parents=True)
    evidence = {"api": args.api, "fixture": args.fixture, "host": platform.platform(),
                "status": "failed", "revision": os.environ.get("GITHUB_SHA")}
    try:
        with tempfile.TemporaryDirectory() as tmp:
            run(args, Path(tmp).resolve() / "fixture", evidence)
    finally:
        report = json.dumps(evidence, indent=2, sort_keys=True)
        print(report)
        (args.output / "evidence.json").write_text(report + "\n", encoding="utf8")


if __name__ == "__main__":
    main()
