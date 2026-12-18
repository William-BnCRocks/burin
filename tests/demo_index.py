"""Check the examples catalog's inline Markdown links offline."""
from pathlib import Path
import re
import sys
from urllib.parse import unquote, urlsplit

ROOT = Path(__file__).resolve().parents[1]
EXAMPLES = ROOT / "examples"
INDEX = EXAMPLES / "README.md"
LIVE = "https://william-bncrocks.github.io/burin/"
SOURCE = re.compile(
    r"https://github\.com/William-BnCRocks/burin/blob/"
    r"(?:gh-pages|[0-9a-f]{40})/app\.js(?:#L[0-9]+(?:-L[0-9]+)?)?"
)

# Skip comments and code, but allow code spans inside link labels.
LINK = re.compile(
    r"<!--.*?-->|^```.*?^```|^~~~.*?^~~~|`[^`\n]*`|"
    r"(?<![!\\])\[[^\]\n]+\]\(\s*(?:<([^>\n]+)>|([^\s)]+))"
    r"""(?:\s+(?:"[^"]*"|'[^']*'))?\s*\)""",
    re.M | re.S,
)


def links(page):
    for match in LINK.finditer(page.read_text(encoding="utf-8")):
        if match.lastindex:
            yield match[1] or match[2]


def local_target(page, href):
    url = urlsplit(href)
    if url.scheme or url.netloc or not url.path:
        return None
    path = unquote(url.path)
    if path.startswith("/") or "\\" in path:
        raise ValueError
    target = page.parent
    for part in Path(path).parts:
        if not target.is_dir():
            raise ValueError
        target = (target / part).resolve(strict=True)
        target.relative_to(ROOT)  # Reject escapes, including through symlinks.
    if path.endswith("/") and not target.is_dir():
        raise ValueError
    return target


def check():
    errors = []
    if not INDEX.is_file():
        return ["missing examples/README.md"]

    required = {EXAMPLES / "authoring/main.zig", EXAMPLES / "screen_gallery.html"}
    for pattern in ("*.zig", "*/README.md", "*/build.zig", "templates/*.zig", "templates/*.md"):
        required.update(p for p in EXAMPLES.glob(pattern) if p.is_file())

    catalog = set(links(INDEX))
    for href in sorted(catalog):
        try:
            required.discard(local_target(INDEX, href))
        except (ValueError, OSError, RuntimeError):
            errors.append(f"examples/README.md: broken or unsafe link {href}")
    for path in sorted(required):
        errors.append(f"examples/README.md: missing link to {path.relative_to(EXAMPLES)}")
    if LIVE not in catalog:
        errors.append(f"examples/README.md: missing link to {LIVE}")
    if not any(SOURCE.fullmatch(href) for href in catalog):
        errors.append("examples/README.md: missing GitHub app.js link (gh-pages or full commit)")

    for href in links(ROOT / "README.md"):
        try:
            if local_target(ROOT / "README.md", href) == INDEX:
                break
        except (ValueError, OSError, RuntimeError):
            continue
    else:
        errors.append("README.md: missing link to examples/README.md")
    return errors


if __name__ == "__main__":
    try:
        problems = check()
    except OSError as error:
        sys.exit(str(error))
    if problems:
        sys.exit("\n".join(problems))
