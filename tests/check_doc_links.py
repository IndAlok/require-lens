"""Check relative Markdown links in the README and documentation."""
from __future__ import annotations

import re
from pathlib import Path
from urllib.parse import unquote, urlsplit


ROOT = Path(__file__).resolve().parents[1]
LINK = re.compile(r"(?<!!)\[[^\]]+\]\(([^)]+)\)")
FENCE = re.compile(r"^\s*(```+|~~~+)")


def markdown_files() -> list[Path]:
    return [*sorted(ROOT.glob("*.md")), *sorted((ROOT / "docs").rglob("*.md")),
            *sorted((ROOT / ".github").rglob("*.md"))]


def check() -> int:
    failures = 0
    files = markdown_files()
    for source in files:
        inside_fence = False
        for line_number, line in enumerate(source.read_text(encoding="utf-8").splitlines(), 1):
            fence = FENCE.match(line)
            if fence:
                inside_fence = not inside_fence
                continue
            if inside_fence:
                continue
            for raw_target in LINK.findall(line):
                target = raw_target.strip().split()[0].strip("<>")
                parsed = urlsplit(target)
                if parsed.scheme or target.startswith("//") or not parsed.path:
                    continue
                linked = (source.parent / unquote(parsed.path)).resolve()
                if not linked.exists():
                    print(f"{source.relative_to(ROOT)}:{line_number}: broken link: {target}")
                    failures += 1
    if failures:
        return 1
    print(f"Markdown links: PASS ({len(files)} files)")
    return 0


if __name__ == "__main__":
    raise SystemExit(check())
