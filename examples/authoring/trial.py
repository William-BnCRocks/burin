"""Run after zig build author -Dsluice=false -j2. Uses only Python's stdlib."""
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
CLI = ROOT / "zig-out/bin/burin-author"


def invoke(args):
    return subprocess.run([CLI, *args], capture_output=True, check=False)


def success(args):
    result = invoke(args)
    assert result.returncode == 0 and not result.stderr, result
    assert result.stdout and result.stdout == invoke(args).stdout
    return result.stdout


def reject(args, code):
    result = invoke(args)
    assert result.returncode == 1 and not result.stdout, result
    diagnostic = json.loads(result.stderr)
    assert diagnostic["error"] == code and diagnostic["hint"], diagnostic
    assert diagnostic["replay"] == args
    again = invoke(diagnostic["replay"])
    assert again.returncode == 1 and not again.stdout and again.stderr == result.stderr
    return diagnostic["menu"]


cases = [
    ("editorial", "stacked", "reserve,book", "reserve", "Reserve seats"),
    ("instrument", "compact", "book", "book", "Book seats"),
    ("gallery", "inline_row", "hold,reserve", "hold", "Hold seats"),
]

with tempfile.TemporaryDirectory() as directory:
    tmp = Path(directory)
    for name in ("event.zig", "repair.zig", "family.zig"):
        shutil.copy(HERE / name, tmp)
    shutil.copytree(HERE / "family", tmp / "family")
    checks = ['const std = @import("std");', 'const ui = @import("event.zig");']
    for family, layout, allowed, answer, label in cases:
        args = ["direct", family, layout, allowed]
        menu = json.loads(success(args))
        assert menu["family"] == family and menu["layout"] == layout
        assert [item["id"] for item in menu["choices"]] == (
            ["reserve", "book"] if family == "editorial" else [answer]
        )
        assert {"id": answer, "action": label} in menu["choices"]
        wrong = "hold" if family != "gallery" else "book"
        assert reject(args + [wrong], "DisallowedAction") == menu
        assert reject(args + ['book"\n.gallery'], "UnknownAction") == menu
        reject(args + [answer, "stacked"], "InvalidArguments")
        (tmp / f"{family}.zig").write_bytes(success(args + [answer]))
        checks.append(f"""test "{family}" {{
            const e = @import("{family}.zig").poster;
            try std.testing.expect(e.family == .{family} and e.policy == .{layout});
            try std.testing.expectEqualStrings("{label}", e.action);
            try ui.verify(e);
        }}""")
        print(f"{family} {layout} {answer} accepted, {wrong} rejected and replayed", flush=True)

    reject(["direct", "other", "stacked", "all"], "UnknownFamily")
    reject(["direct", "gallery", "prefer_inline", "all"], "UnknownLayout")
    for value in ("", "book,", "all,hold", "bogus"):
        reject(["direct", "editorial", "compact", value], "InvalidAllowList")
    reject(["direct", "gallery", "compact", "book,book"], "DuplicateAction")
    row = ["direct", "instrument", "inline_row"]
    assert reject(row + ["reserve"], "NoFit")["choices"] == []
    assert reject(row + ["all", "reserve"], "NoFit") == json.loads(success(row + ["all"]))

    (tmp / "trial.zig").write_text("\n".join(checks))
    (tmp / "options.zig").write_text("pub const enable_sluice = false;\n")
    subprocess.run([
        "zig", "test", "-j2", "--dep", "burin", "-Mroot=trial.zig",
        "--dep", "burin_build_options", f"-Mburin={ROOT / 'src/root.zig'}",
        "-Mburin_build_options=options.zig",
    ], cwd=tmp, check=True)
