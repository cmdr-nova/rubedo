#!/usr/bin/env python3
"""Select relevant Python E2E files for the local gate."""

import argparse
import fnmatch
import json
import os
import re
import subprocess
import sys
import tomllib
from collections.abc import Collection
from pathlib import Path

import scenario_files

ROOT = Path(__file__).resolve().parents[1]
E2E = ROOT / "e2e"
# run.py records each test's last duration here (test/scratch.py's root)
DURATIONS = (
    Path(os.environ.get("ALBEDO_TEST_TMP", "/tmp/albedo-tests")) / "e2e-durations.json"
)
CAP_SECONDS = 90.0
SMOKE = [
    "http_consumer_test.py:HTTPConsumerTest.test_identified_chat_reconnects_and_reconciles_durable_history",
    "python_test.py:PythonToolsTests.test_results_reach_the_model_as_a_json_line_then_the_output",
    "agents_test.py:AgentsTests.test_children_boot_answer_and_close_with_their_kernels",
    "lifecycle_test.py:LifecycleTest.test_an_upgrade_offered_for_a_package_rebuild_keeps_sessions_and_effects",
    # Every extension's instructions and every plugin module meet here.
    "api_docs_test.py:ApiDocsTest.test_every_public_call_is_named_for_the_model",
]
IGNORED_TOKENS = {
    "src",
    "priv",
    "albedo",
    "daemon",
    "harness",
    "extensions",
    "gleam",
    "py",
    "go",
    "test",
    "internal",
}


def changed() -> list[str]:
    if (ROOT / ".jj").is_dir() and not (ROOT / ".git").exists():
        jj = [
            "jj",
            "--ignore-working-copy",
            "--no-pager",
            "--color=never",
            "diff",
            "--name-only",
        ]
        commands = [[*jj, "--from", "trunk()"], [*jj, "-r", "@"]]
    else:
        commands = [
            ["git", "diff", "--name-only", "origin/main...HEAD"],
            ["git", "diff", "--name-only"],
            ["git", "diff", "--cached", "--name-only"],
            ["git", "ls-files", "--others", "--exclude-standard"],
        ]
    paths = set()
    for command in commands:
        result = subprocess.run(
            command, cwd=ROOT, text=True, capture_output=True, check=False
        )
        paths.update(line for line in result.stdout.splitlines() if line)
    return sorted(paths)


def tokens(path: str) -> set[str]:
    return {
        token.lower()
        for token in re.findall(r"[a-zA-Z0-9]+", path)
        if token.lower() not in IGNORED_TOKENS
    }


def durations() -> dict[str, float]:
    try:
        data = json.loads(DURATIONS.read_text())
    except OSError, ValueError:
        return {}
    result: dict[str, float] = {}
    for name in scenario_files.files():
        prefix = name.stem + "."
        result[name.name] = sum(
            value for key, value in data.items() if key.startswith(prefix)
        )
        for key, value in data.items():
            if key.startswith(prefix):
                result[f"{name.name}:{key[len(prefix) :]}"] = value
    return result


def select(paths: Collection[str]) -> tuple[list[str], dict[str, str]]:
    rules = tomllib.loads((E2E / "areas.toml").read_text())["areas"]
    reasons = dict.fromkeys(SMOKE, "required smoke coverage")
    candidates = {}
    must_keep = set()
    for path in paths:
        if path in {"e2e/harness.py", "e2e/run.py", "e2e/scenario_files.py"}:
            for name in SMOKE:
                reasons[name] = f"E2E infrastructure change {path}"
            continue
        if scenario_files.is_scenario(path):
            name = Path(path).name
            if scenario_files.find(name):
                candidates[name] = f"changed {path}"
                must_keep.add(name)
            continue
        # An extension's own scenarios cover every change inside it.
        parts = Path(path).parts
        if len(parts) > 2 and parts[0] == "extensions":
            for scenario in scenario_files.extension_files(parts[1]):
                candidates[scenario.name] = f"{path} is inside extension {parts[1]}"
                must_keep.add(scenario.name)
        for pattern, files in rules.items():
            if fnmatch.fnmatch(path, pattern):
                for name in files:
                    candidates[name] = f"{path} matches {pattern}"
                    must_keep.add(name)
                break
        path_tokens = tokens(path)
        for test in scenario_files.files():
            shared = path_tokens & tokens(test.stem)
            if shared:
                candidates.setdefault(
                    test.name, f"token match {', '.join(sorted(shared))} from {path}"
                )
    # A required whole file already includes its smoke method. Keep smoke
    # narrow for files that only matched heuristically.
    smoke = {name for name in SMOKE if name.split(":", 1)[0] not in must_keep}
    smoke_files = {name.split(":", 1)[0] for name in smoke}
    selected = smoke | (candidates.keys() - smoke_files)
    if not candidates and not paths:
        print("no changed paths; using smoke coverage", file=sys.stderr)
    timing = durations()
    total = sum(timing.get(name, 0) for name in selected)
    if total > CAP_SECONDS:
        kept = smoke | must_keep
        budget = max(0, CAP_SECONDS - sum(timing.get(name, 0) for name in kept))
        ranked = sorted(
            (name for name in selected if name not in kept),
            key=lambda name: timing.get(name, 0),
        )
        for name in ranked:
            cost = timing.get(name, 0)
            if cost <= budget or not timing:
                kept.add(name)
                budget -= cost
            else:
                print(
                    (
                        f"dropped {name} ({cost:.1f}s): local E2E budget is "
                        f"{CAP_SECONDS:.0f}s; run --full"
                    ),
                    file=sys.stderr,
                )
        selected = kept
    for name in selected:
        reasons.setdefault(name, candidates.get(name, "required smoke coverage"))
    return sorted(selected), reasons


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--print-reasons", action="store_true")
    args = parser.parse_args()
    names, reasons = select(changed())
    for name in names:
        print(name)
        if args.print_reasons:
            print(f"# {name}: {reasons[name]}", file=sys.stderr)
    print(f"selected e2e files ({len(names)}): {', '.join(names)}", file=sys.stderr)


if __name__ == "__main__":
    main()
