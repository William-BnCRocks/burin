"""Guard the framework examples' one-source boundary. Run from the repository root."""
from pathlib import Path
import re

APPS = ("examples/navigation.zig", "examples/departures.zig")
ENTRIES = ("src/component_wasm.zig", "scripts/component_site.zig", "src/component_abi.zig")
CORE = "src/components.zig"
HOSTS = ("hosts/windows/burin_components.c", "hosts/linux/burin_components_gtk.c",
         "hosts/macos/BurinComponents.m", "hosts/ios/BurinComponents.m",
         "hosts/android/BurinComponents.java", "hosts/android/burin_components_jni.c",
         "src/navigation.js", "src/components.css")
RENDERERS = ("src/component_html.zig", "src/component_native.zig", "src/component_input.zig")


def audit(files):
    errors = []
    # Examine the actual component entry points, not the legacy GPU theme API.
    model = files[CORE]
    if re.search(r'\b(?:Theme|Palette|Tokens|ColorScheme)\w*\s*=\s*enum\b', model, re.I):
        errors.append("closed framework palette")
    if not re.search(r'\btokens\s*:\s*\?Tokens\s*=\s*null\b', model):
        errors.append("tokens must be optional")

    build = re.sub(r'\s+', '', files["build.zig"])
    for path in ENTRIES:
        if build.count(f'componentModule(b,app_source,"{path}",') != 1:
            errors.append("different app source for " + path)
        # Ignore only top-level Zig test bodies. Production declarations
        # after tests remain in scope and are covered by the mutation below.
        runtime = re.sub(r'^test "[^"\n]+" \{\n.*?^\}\s*$', '', files[path], flags=re.M | re.S)
        code = re.sub(r'\s+', '', runtime)
        if 'constapp=@import("application").app;' not in code or '.pages=&.' in code:
            errors.append("local UI tree in " + path)
    if 'constapp=b.createModule(.{.root_source_file=source,' not in build or \
            'm.addImport("application",app);' not in build:
        errors.append("application bypasses shared source")

    labels = set()
    for path in APPS:
        source = files[path]
        # These two reference apps must remain pure shared Zig. Platform code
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
    return errors


def main():
    files = {p: Path(p).read_text(encoding="utf8") for p in
             APPS + ENTRIES + HOSTS + RENDERERS + (CORE, "build.zig")}
    for path in Path("hosts").rglob("*"):
        if path.is_file() and path.suffix.lower() in {
                ".zig", ".m", ".mm", ".java", ".kt", ".swift", ".c", ".cpp", ".html", ".js", ".mjs"}:
            files[path.as_posix()] = path.read_text(encoding="utf8")
    errors = audit(files)
    if errors:
        raise SystemExit("\n".join(errors))
    # Mutation checks exercise the real inputs without writing the checkout.
    mutations = [
        (CORE, files[CORE] + "\npub const Theme = enum { light, dark };", "closed framework"),
        (CORE, files[CORE].replace("?Tokens = null", "Tokens = .{}"), "tokens must"),
        ("build.zig", files["build.zig"].replace('app_source, "src/component_abi.zig"',
                                                'native_only, "src/component_abi.zig"'), "different app"),
        (APPS[0], files[APPS[0]] + '\nconst view = @import("ios.zig");', "platform-specific"),
        ("hosts/ios/Fork.swift", 'Text("Postmark")', "app-specific platform file"),
        (HOSTS[4], files[HOSTS[4]] + '\nbutton.setText("Inbox");', "app literal"),
        (ENTRIES[2], files[ENTRIES[2]] + '\nconst second = ui.App{ .pages = &.{} };', "local UI"),
        (ENTRIES[0], files[ENTRIES[0]] + '\nconst fork = ui.App{ .pages = &.{} };', "local UI"),
    ]
    for path, mutant, reason in mutations:
        if not any(e.startswith(reason) for e in audit({**files, path: mutant})):
            raise SystemExit(f"missed mutation: {path} ({reason})")
    print(f"Component architecture passed, {len(mutations)} mutations rejected")


if __name__ == "__main__":
    main()
