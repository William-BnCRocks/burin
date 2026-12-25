"""Guard the framework examples' one-source boundary. Run from the repository root."""
from pathlib import Path
import re

APPS = ("examples/navigation.zig", "examples/departures.zig", "examples/templates/workspace.zig", "examples/tasks.zig")
ENTRIES = ("src/component_wasm.zig", "scripts/component_site.zig", "src/component_abi.zig",
           "scripts/etch_preview_gen.zig")
PREVIEW = ("scripts/component_preview.py", "scripts/verify_views.mjs", "tests/etch_preview_fixture.zig",
           "tests/etch_preview_media.zig", "tests/etch_preview_wasm.mjs", "examples/templates/workspace.md")
CORE = "src/components.zig"
HOSTS = ("hosts/windows/burin_components.c", "hosts/linux/burin_components_gtk.c",
         "hosts/macos/BurinComponents.m", "hosts/ios/BurinComponents.m",
         "hosts/android/BurinComponents.java", "hosts/android/burin_components_jni.c",
         "src/navigation.js", "src/components.css", "src/surface.js", "src/surface.css")
RENDERERS = ("src/component_html.zig", "src/component_native.zig", "src/component_input.zig")


def audit(files):
    errors = []
    # Examine the actual component entry points, not the legacy GPU theme API.
    model = files[CORE]
    if re.search(r'\b(?:Theme|Palette|Tokens|ColorScheme)\w*\s*=\s*enum\b', model, re.I):
        errors.append("closed framework palette")
    if not re.search(r'\btokens\s*:\s*\?Tokens\s*=\s*null\b', model):
        errors.append("tokens must be optional")
    # The app name stays opt-in text. Legacy navigation and panel stay opt-in.
    flat = re.sub(r'\s+', '', model)
    if 'show_name:bool=false,' not in flat:
        errors.append("implicit shell default")
    if 'navigation:[]constLink=&.{},' not in flat or 'panel:[]constNode=&.{},' not in flat:
        errors.append("legacy opt-in removed")
    # Additional Zig examples, helper modules, assets and docs are welcome.
    # A second UI in host source within a template is a platform-specific fork.
    for path in files:
        if path.startswith("examples/templates/") and Path(path).suffix.lower() in {
                ".html", ".css", ".js", ".mjs", ".swift", ".java", ".kt", ".m", ".mm", ".c", ".cpp"}:
            errors.append("platform-specific template " + path)

    # Zig packages contain only the files and directory trees in .paths.
    # Keep the documented commands usable after fetching a release.
    section = re.search(r"\.paths\s*=\s*\.\{([^}]*)\}", files["build.zig.zon"])
    shipped = set(re.findall(r'^\s*"([^"]+)"\s*,', section[1], re.M)) if section else set()
    for path in APPS + ENTRIES + PREVIEW:
        if not any(path == root or path.startswith(root + "/") for root in shipped):
            errors.append("missing package input " + path)

    build = re.sub(r'\s+', '', files["build.zig"])
    for path in ENTRIES:
        if build.count(f'componentModule(b,app_source,"{path}",') != 1:
            errors.append("different app source for " + path)
        # Ignore only top-level Zig test bodies. Production declarations
        # after tests remain in scope and are covered by the mutation below.
        runtime = re.sub(r'^test "[^"\n]+" \{\n.*?^\}\s*$', '', files[path], flags=re.M | re.S)
        code = re.sub(r'\s+', '', runtime)
        shared_app = ('constapp=@import("application").app;' in code or
                      'constapplication=@import("application");constapp=application.app;' in code)
        if not shared_app or '.pages=&.' in code:
            errors.append("local UI tree in " + path)
    if 'constapp=b.createModule(.{.root_source_file=source,' not in build or \
            'm.addImport("application",app);' not in build:
        errors.append("application bypasses shared source")

    labels = set()
    for path in APPS:
        source = files[path]
        # The reference apps must remain pure shared Zig. Platform code
        # belongs to framework adapters. This is not a restriction on user apps.
        imports = set(re.findall(r'@import\s*\(\s*"([^"]+)"', source))
        if imports - {"burin", "std"} or re.search(
                r'@embedFile|\bbuiltin\b|\btarget\.os\b|<(?:div|main|form|script|style|button)\b', source):
            errors.append("platform-specific UI in " + path)
        if len(re.findall(r'\bpub\s+const\s+app\s*:\s*ui\.App\b', source)) != 1:
            errors.append("missing shared app in " + path)
        labels.update(re.findall(r'\.(?:name|title|label|path|action)\s*=\s*"([^"]{4,})"', source))
    # Include new adapters too. Only distinctive app names and routes are
    # reserved outside the component adapters, not common words like "Send".
    identities = set()
    for path in APPS:
        identities.update(re.findall(r'\.(?:name|path)\s*=\s*"([^"]{6,})"', files[path]))
    for path, source in files.items():
        if path.startswith("hosts/") and path not in HOSTS:
            if any(value in source for value in identities):
                errors.append("app-specific platform file " + path)
    for path in HOSTS + ENTRIES + RENDERERS:
        # Synthetic Zig test trees are deliberately independent of the apps.
        code = re.split(r'(?m)^test\s+"', files[path])[0] if path.endswith(".zig") else files[path]
        for label in labels:
            if f'"{label}"' in code or f"'{label}'" in code or f">{label}<" in code:
                errors.append(f"app literal copied into {path}: {label}")
        if re.search(r'\bdata-theme\s*=|@tagName\(app\.theme\)', code):
            errors.append("palette identity leaked into " + path)
    # Renderers draw app nodes. They add no header, launcher or brand of their
    # own; typed palette buttons and app-authored nodes remain ordinary content.
    for path in RENDERERS + ("src/components.css",):
        code = re.split(r'(?m)^test\s+"', files[path])[0]
        if re.search(r'<header\b|\.burin\s*(?:>\s*)?header\b', code):
            errors.append("implicit header in " + path)
        for line in code.splitlines():
            if re.search(r'\bapp\.name\b', line) and 'show_name' not in line or \
                    re.search(r'\bapp\.(?:commands|command_label)\b', line) and '"<' in line:
                errors.append("implicit shell control in " + path)
        for options in re.findall(r'pub const DocumentOptions = struct \{(.*?)\n\};', code, re.S):
            if re.search(r'\b(?:header|brand|logo)(?:_\w+)?\s*:', options):
                errors.append("private renderer option in " + path)
    return errors


def main():
    files = {p: Path(p).read_text(encoding="utf8") for p in
             APPS + ENTRIES + PREVIEW + HOSTS + RENDERERS + (CORE, "build.zig", "build.zig.zon")}
    for path in Path("hosts").rglob("*"):
        if path.is_file() and path.suffix.lower() in {
                ".zig", ".m", ".mm", ".java", ".kt", ".swift", ".c", ".cpp", ".html", ".js", ".mjs"}:
            files[path.as_posix()] = path.read_text(encoding="utf8")
    for path in Path("examples/templates").rglob("*"):
        if path.is_file():
            files.setdefault(path.as_posix(), "")
    errors = audit(files)
    if errors:
        raise SystemExit("\n".join(errors))
    additions = {"examples/templates/new_layout.zig": "", "examples/templates/assets/mark.svg": ""}
    if audit({**files, **additions}):
        raise SystemExit("editable templates must accept new Zig layouts and assets")
    # Mutation checks exercise the real inputs without writing the checkout.
    mutations = [
        ("build.zig.zon", files["build.zig.zon"].replace('"scripts/etch_preview_gen.zig"', '"missing"'),
         "missing package input scripts/etch_preview_gen.zig"),
        ("build.zig.zon", files["build.zig.zon"].replace('"tests/etch_preview_media.zig"', '"missing"'),
         "missing package input tests/etch_preview_media.zig"),
        (ENTRIES[3], files[ENTRIES[3]].replace('@import("application")', '@import("other")'), "local UI"),
        (ENTRIES[3], files[ENTRIES[3]] + '\nconst fork = ui.App{ .pages = &.{} };', "local UI"),
        (CORE, files[CORE] + "\npub const Theme = enum { light, dark };", "closed framework"),
        (CORE, files[CORE].replace("?Tokens = null", "Tokens = .{}"), "tokens must"),
        ("build.zig", files["build.zig"].replace('app_source, "src/component_abi.zig"',
                                                'native_only, "src/component_abi.zig"'), "different app"),
        (APPS[0], files[APPS[0]] + '\nconst view = @import("ios.zig");', "platform-specific"),
        ("hosts/ios/Fork.swift", 'Text("Postmark")', "app-specific platform file"),
        (HOSTS[4], files[HOSTS[4]] + '\nbutton.setText("Inbox");', "app literal"),
        (ENTRIES[2], files[ENTRIES[2]] + '\nconst second = ui.App{ .pages = &.{} };', "local UI"),
        (ENTRIES[0], files[ENTRIES[0]] + '\nconst fork = ui.App{ .pages = &.{} };', "local UI"),
        (CORE, files[CORE].replace("show_name: bool = false", "show_name: bool = true"), "implicit shell default"),
        (CORE, files[CORE].replace("panel: []const Node = &.{},", ""), "legacy opt-in"),
        (APPS[2], files[APPS[2]] + '\nconst web = @embedFile("workspace.html");', "platform-specific UI"),
        ("examples/templates/workspace_ios.swift", 'Text("Today")', "platform-specific template"),
        (RENDERERS[0], files[RENDERERS[0]].replace('writeAll("<nav>")', 'writeAll("<header><nav>")', 1), "implicit header"),
        ("src/components.css", files["src/components.css"] + ".burin header b{font-weight:700}", "implicit header"),
        (RENDERERS[0], files[RENDERERS[0]].replace('" data-burin-command-ui");', '" data-burin-command-ui");\n'
         '    if (app.commands.len != 0) try out.writeAll("<button data-burin-commands=\\"launcher\\">");'), "implicit shell"),
        (RENDERERS[1], files[RENDERERS[1]].replace("if (self.app.show_name) y +=", "y +="), "implicit shell"),
        (RENDERERS[0], files[RENDERERS[0]].replace("fragments: bool = false,", "fragments: bool = false,\n    brand: Text = \"\","), "private renderer"),
    ]
    for path, mutant, reason in mutations:
        if not any(e.startswith(reason) for e in audit({**files, path: mutant})):
            raise SystemExit(f"missed mutation: {path} ({reason})")
    print(f"Component architecture passed, {len(mutations)} mutations rejected")


if __name__ == "__main__":
    main()
