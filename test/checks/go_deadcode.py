#!/usr/bin/env python3
"""Reports Go functions that no supported platform's program or tests reach.

`deadcode` analyzes one GOOS at a time, so a function called only from a file
built for another platform, such as a `//go:build linux` test, reads as dead on
the host. This runs it for each platform in PLATFORMS and reports a function
only when every platform that compiles its file finds it unreachable.

Usage: test/checks/go_deadcode.py [module_dir]
"""

import json
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import subproc

ROOT = Path(__file__).resolve().parents[2]
PLATFORMS = ("linux", "darwin")
PATTERNS = ("./internal/...", "./cmd/...")
FILE_LISTS = "{{.Dir}}\t" + "".join(
    f"{{{{range .{field}}}}}{{{{.}}}} {{{{end}}}}"
    for field in ("GoFiles", "TestGoFiles", "XTestGoFiles")
)


def _run(module: Path, goos: str, *args: str) -> str:
    env = {**os.environ, "GOOS": goos, "CGO_ENABLED": "0"}
    return subproc.run(
        args, cwd=module, env=env, check=True, capture_output=True, text=True
    ).stdout


def _compiled(module: Path, goos: str) -> set[str]:
    files: set[str] = set()
    for line in _run(
        module, goos, "go", "list", "-f", FILE_LISTS, *PATTERNS
    ).splitlines():
        directory, _, names = line.partition("\t")
        files.update(str(Path(directory, name)) for name in names.split())
    return files


def _dead(module: Path, goos: str) -> dict[tuple[str, str], str]:
    output = _run(module, goos, "deadcode", "-test", "-json", *PATTERNS)
    found: dict[tuple[str, str], str] = {}
    for package in json.loads(output) or []:
        for func in package["Funcs"]:
            position = func["Position"]
            file = str((module / position["File"]).resolve())
            location = (
                f"{os.path.relpath(file, module)}:{position['Line']}:{position['Col']}"
            )
            found[file, func["Name"]] = f"{location}: unreachable func: {func['Name']}"
    return found


def main() -> int:
    module = ROOT / (sys.argv[1] if len(sys.argv) > 1 else "cli")
    compiled = {goos: _compiled(module, goos) for goos in PLATFORMS}
    dead = {goos: _dead(module, goos) for goos in PLATFORMS}
    reports: dict[tuple[str, str], str] = {}
    for findings in dead.values():
        for key, report in findings.items():
            builders = [goos for goos in PLATFORMS if key[0] in compiled[goos]]
            if all(key in dead[goos] for goos in builders):
                reports[key] = report
    for report in sorted(reports.values()):
        print(report, file=sys.stderr)
    return 1 if reports else 0


if __name__ == "__main__":
    sys.exit(main())
