#!/usr/bin/env python3
"""Select the Python E2E scenarios the local gate runs, as pytest node ids.

Selections are named by file basename, or ``basename::test_function`` for one
scenario; main() prints each as a path pytest accepts.
"""

import argparse
import fnmatch
import os
import re
import sys
import tomllib
import xml.etree.ElementTree as ElementTree
from collections.abc import Collection
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "test"))

import scenario_files
import subproc

ROOT = Path(__file__).resolve().parents[1]
E2E = ROOT / "e2e"
# test.sh has pytest record each scenario's last duration here, in JUnit XML
# (test/scratch.py's root).
DURATIONS = Path(os.environ.get("ALBEDO_TEST_TMP", "/tmp/albedo-tests")) / "e2e.xml"
CAP_SECONDS = 90.0
SMOKE = [
    "http_consumer_test.py::test_identified_chat_reconnects_and_reconciles_durable_history",
    "python_test.py::test_results_reach_the_model_as_a_json_line_then_the_output",
    "agents_test.py::test_children_boot_answer_and_close_with_their_kernels",
    "lifecycle_test.py::test_an_upgrade_offered_for_a_package_rebuild_keeps_sessions_and_effects",
    # Every extension's instructions and every plugin module meet here.
    "api_docs_test.py::test_every_public_call_is_named_for_the_model",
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
        result = subproc.run(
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
    """Each scenario's and each file's duration in the last recorded run."""
    try:
        cases = ElementTree.parse(DURATIONS).iter("testcase")
        recorded = [
            (
                case.get("classname", ""),
                case.get("name", ""),
                float(case.get("time", 0)),
            )
            for case in cases
        ]
    except OSError, ElementTree.ParseError, ValueError:
        return {}
    result: dict[str, float] = {}
    for module, test, seconds in recorded:
        # importlib mode names a module by its dotted path from the root.
        name = module.rpartition(".")[2] + ".py"
        result[name] = result.get(name, 0) + seconds
        result[f"{name}::{test}"] = seconds
    return result


_INFRA_FILES = frozenset(
    {"e2e/harness.py", "e2e/fake_provider.py", "e2e/scenario_files.py"}
)


def _add_extension_candidates(
    path: str,
    composition: dict[str, list[str]],
    candidates: dict[str, str],
    must_keep: set[str],
) -> None:
    # Extension-owned scenarios and shared composition are both mandatory.
    parts = Path(path).parts
    if len(parts) <= 2 or parts[0] != "extensions":
        return
    extension = parts[1]
    names = [scenario.name for scenario in scenario_files.extension_files(extension)]
    for name in (*names, *composition.get(extension, ())):
        candidates[name] = f"{path} is inside extension {extension}"
        must_keep.add(name)


def _add_area_candidates(
    path: str,
    rules: dict[str, list[str]],
    candidates: dict[str, str],
    must_keep: set[str],
) -> None:
    for pattern, files in rules.items():
        if fnmatch.fnmatch(path, pattern):
            for name in files:
                candidates[name] = f"{path} matches {pattern}"
                must_keep.add(name)
            return


def _add_token_candidates(path: str, candidates: dict[str, str]) -> None:
    path_tokens = tokens(path)
    for test in scenario_files.files():
        shared = path_tokens & tokens(test.stem)
        if shared:
            candidates.setdefault(
                test.name, f"token match {', '.join(sorted(shared))} from {path}"
            )


def _collect_candidates(
    paths: Collection[str],
    rules: dict[str, list[str]],
    composition: dict[str, list[str]],
    reasons: dict[str, str],
) -> tuple[dict[str, str], set[str]]:
    candidates: dict[str, str] = {}
    must_keep: set[str] = set()
    for path in paths:
        if path in _INFRA_FILES:
            for name in SMOKE:
                reasons[name] = f"E2E infrastructure change {path}"
            continue
        if scenario_files.is_scenario(path):
            name = Path(path).name
            if scenario_files.find(name):
                candidates[name] = f"changed {path}"
                must_keep.add(name)
            continue
        _add_extension_candidates(path, composition, candidates, must_keep)
        _add_area_candidates(path, rules, candidates, must_keep)
        _add_token_candidates(path, candidates)
    return candidates, must_keep


def _trim_to_budget(
    selected: set[str],
    smoke: set[str],
    must_keep: set[str],
    timing: dict[str, float],
) -> set[str]:
    total = sum(timing.get(name, 0) for name in selected)
    if total <= CAP_SECONDS:
        return selected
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
    return kept


def select(paths: Collection[str]) -> tuple[list[str], dict[str, str]]:
    config = tomllib.loads((E2E / "areas.toml").read_text())
    reasons = dict.fromkeys(SMOKE, "required smoke coverage")
    candidates, must_keep = _collect_candidates(
        paths, config["areas"], config["extension_composition"], reasons
    )
    # A required whole file already includes its smoke method. Keep smoke
    # narrow for files that only matched heuristically.
    smoke = {name for name in SMOKE if name.split("::", 1)[0] not in must_keep}
    smoke_files = {name.split("::", 1)[0] for name in smoke}
    selected = smoke | (candidates.keys() - smoke_files)
    if not candidates and not paths:
        print("no changed paths; using smoke coverage", file=sys.stderr)
    selected = _trim_to_budget(selected, smoke, must_keep, durations())
    for name in selected:
        reasons.setdefault(name, candidates.get(name, "required smoke coverage"))
    return sorted(selected), reasons


def node_id(name: str) -> str:
    """A selection as a pytest node id relative to the repository root."""
    file, sep, test = name.partition("::")
    path = scenario_files.find(file)
    assert path is not None, file
    return f"{path.relative_to(ROOT)}{sep}{test}"


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--print-reasons", action="store_true")
    args = parser.parse_args()
    names, reasons = select(changed())
    for name in names:
        print(node_id(name))
        if args.print_reasons:
            print(f"# {name}: {reasons[name]}", file=sys.stderr)
    print(f"selected e2e files ({len(names)}): {', '.join(names)}", file=sys.stderr)


if __name__ == "__main__":
    main()
