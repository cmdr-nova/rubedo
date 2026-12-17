#!/usr/bin/env python3
"""Requires every first-party Go //nolint:gosec directive to name a G### rule ID.

Broad `//nolint:gosec` comments hide which security rule is suppressed and can
silently mask new findings on the same line. Requiring the concrete `G###` code
in the explanation keeps suppressions reviewable.

Usage: test/checks/go_gosec_codes.py [module_dir]
"""

import re
import sys
from collections.abc import Iterator
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SKIP_DIRS = frozenset({"vendor", "third_party"})

_GO_TOKEN = re.compile(
    r"//(?P<comment>[^\n]*)"
    r"|/\*[\s\S]*?\*/"
    r"|`[^`]*`"
    r'|"(?:\\.|[^"\\\n])*"'
    r"|'(?:\\.|[^'\\\n])*'"
)
_NOLINT = re.compile(
    r"^\s*nolint:\s*(?P<linters>[A-Za-z0-9_-]+(?:\s*,\s*[A-Za-z0-9_-]+)*)(?P<rest>.*)$"
)
_GOSEC_CODE = re.compile(r"//.*\bG[0-9]{3}\b")


def violations(path: str, text: str) -> Iterator[str]:
    """Yield a diagnostic for each gosec nolint directive missing a G### code."""
    for token in _GO_TOKEN.finditer(text):
        comment = token.group("comment")
        if comment is None:
            continue
        directive = _NOLINT.match(comment)
        if directive is None:
            continue
        linters = [name.strip() for name in directive.group("linters").split(",")]
        if "gosec" not in linters:
            continue
        if _GOSEC_CODE.search(directive.group("rest")) is None:
            line = text.count("\n", 0, token.start()) + 1
            yield (
                f"{path}:{line}: //nolint:gosec must name a G### rule ID "
                f"in its explanation"
            )


def check_tree(module: Path) -> list[str]:
    """Check all first-party Go files under module, skipping vendored dirs."""
    found: list[str] = []
    for path in sorted(module.rglob("*.go")):
        rel = path.relative_to(module)
        if any(part in SKIP_DIRS for part in rel.parts):
            continue
        text = path.read_text(encoding="utf-8")
        found.extend(violations(rel.as_posix(), text))
    return found


def main(argv: list[str] | None = None) -> int:
    """Run the check against the requested Go module directory (default: cli)."""
    args = sys.argv[1:] if argv is None else argv
    module = Path(args[0]) if args else ROOT / "cli"
    if not module.is_absolute():
        module = (Path.cwd() / module).resolve()
    found = check_tree(module)
    for report in found:
        print(report, file=sys.stderr)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
