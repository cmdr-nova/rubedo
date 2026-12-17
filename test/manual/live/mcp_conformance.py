#!/usr/bin/env python3
"""Run the MCP conformance suite's client scenarios against albedo's MCP client.

The suite (github.com/modelcontextprotocol/conformance) starts one server per
scenario and runs a client command with the server's URL. This script builds
the extension package's test tree once and gives the suite itself as that
command: `client <url>` starts a BEAM running
`albedo_ext_mcp/conformance_client` in a fresh ALBEDO_HOME under a scratch
directory, which is removed at the end.

    python3 test/manual/live/mcp_conformance.py --requirements 2026-07-28
    python3 test/manual/live/mcp_conformance.py --scenario tools_call \
        --scenario auth/scope-step-up
    python3 test/manual/live/mcp_conformance.py --scenario initialize \
        --spec-version 2025-11-25

Every scenario is judged against mcp_conformance_baseline.yml, the known
failures beside this script, through the suite's --expected-failures: a
failure it lists is known, any other fails the run, and so does a listed
failure that now passes (stale). Each scenario prints one line: its verdict
(pass, known, skip when no check was scored, FAIL or STALE), the spec version,
its passed and failed check counts, and the entries behind the verdict.
--no-baseline judges by the suite's checks alone. --keep keeps the scratch
directory with every scenario's checks.json and the client's output.
"""

import argparse
import collections
import concurrent.futures
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import textwrap
from dataclasses import dataclass
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "test"))
import subproc

SUITE = "@modelcontextprotocol/conformance@0.2.0-alpha.12"
ROOT = Path(__file__).resolve().parents[3]
PACKAGE = ROOT / "extensions" / "mcp"
ADAPTER = "albedo_ext_mcp@conformance_client"
HOMES = "ALBEDO_CONFORMANCE_HOMES"
BASELINE = Path(__file__).with_name("mcp_conformance_baseline.yml")
# How the suite marks baseline entries in its report.
MARKS = {"~": "known", "✓": "stale", "✗": "new"}


@dataclass
class Outcome:
    scenario: str
    version: str
    passed: bool
    checks: list[dict[str, object]]
    output: str
    judged: dict[str, list[str]]


def client(url: str) -> None:
    """What the suite runs: the adapter in its own ALBEDO_HOME."""
    homes = os.environ[HOMES]
    home = tempfile.mkdtemp(prefix="home-", dir=homes)
    ebins = sorted(str(path) for path in (PACKAGE / "build/dev/erlang").glob("*/ebin"))
    os.environ["ALBEDO_HOME"] = home
    os.environ["ERL_CRASH_DUMP_SECONDS"] = "0"
    os.chdir(home)
    # The scratch path marks the VM so leftovers can be found by it.
    os.execvp(
        "erl",  # noqa: S607
        [
            "erl",
            "-noshell",
            "-conformance_homes",
            homes,
            "-pa",
            *ebins,
            "-eval",
            f"'{ADAPTER}':main().",
            "-extra",
            url,
        ],
    )


def suite(*arguments: str, timeout: float) -> subprocess.CompletedProcess[str]:
    return subproc.run(
        ["npx", "--yes", SUITE, *arguments],
        capture_output=True,
        text=True,
        timeout=timeout,
        check=False,
    )


def required(revision: str) -> list[str]:
    """The client scenarios a revision requires and those it runs unscored."""
    listing = suite("list", "--requirements", revision, timeout=300).stdout
    names: list[str] = []
    in_clients = False
    for line in listing.splitlines():
        if line.startswith("Client scenarios"):
            in_clients = True
        elif not line.startswith("  "):
            in_clients = in_clients and line.strip() != ""
        match = re.match(r"\s+- (\S+)( \[client\])?$", line)
        if match and (in_clients or match.group(2)):
            names.append(match.group(1))
    return names


def judged(output: str) -> dict[str, list[str]]:
    """The baseline entries the suite reported as known, stale, or new."""
    found: dict[str, list[str]] = {kind: [] for kind in MARKS.values()}
    for reported in output.splitlines():
        match = re.match(r"  ([~✓✗]) (\S+)$", reported)
        if match:
            found[MARKS[match.group(1)]].append(match.group(2))
    return found


def scenario_run(
    name: str,
    version: str | None,
    force: bool,
    options: argparse.Namespace,
    scratch: Path,
) -> Outcome:
    results = Path(tempfile.mkdtemp(prefix="results-", dir=scratch))
    arguments = [
        "client",
        "--command",
        f"{sys.executable} {Path(__file__).resolve()} client",
        "--scenario",
        name,
        "--timeout",
        str(options.timeout),
        "-o",
        str(results),
    ]
    if not options.no_baseline:
        arguments += ["--expected-failures", str(BASELINE)]
    if version:
        arguments += ["--spec-version", version]
    if force:
        arguments.append("--force")
    finished = suite(*arguments, timeout=options.timeout / 1000 + 120)
    output = finished.stdout + finished.stderr
    checks: list[dict[str, object]] = []
    for path in results.rglob("checks.json"):
        checks += json.loads(path.read_text())
    for path in results.rglob("stdout.txt"):
        output += "\n--- client stdout ---\n" + path.read_text()
    shown = version or "default"
    passed = finished.returncode == 0
    return Outcome(name, shown, passed, checks, output, judged(output))


def verdict(outcome: Outcome) -> str:
    """The suite's judgement, with what the baseline made of it."""
    statuses = [check.get("status") for check in outcome.checks]
    if outcome.judged["stale"]:
        return "STALE"
    if not outcome.passed:
        return "FAIL"
    if outcome.judged["known"]:
        return "known"
    if "SUCCESS" in statuses or "FAILURE" in statuses:
        return "pass"
    return "skip"


def line(outcome: Outcome) -> str:
    statuses = [check.get("status") for check in outcome.checks]
    entries = [
        f"{kind}: {' '.join(names)}" for kind, names in outcome.judged.items() if names
    ]
    failing = {
        f"{check.get('id')}={check.get('status')}"
        for check in outcome.checks
        if check.get("status") in ("FAILURE", "WARNING")
    }
    counts = f"{statuses.count('SUCCESS')} ok / {statuses.count('FAILURE')} failed"
    columns = [
        f"{verdict(outcome):5}",
        f"{outcome.version:10}",
        f"{outcome.scenario:40}",
        f"{counts:20}",
        "; ".join(entries) or " ".join(sorted(failing)),
    ]
    return "  ".join(columns)


def why(outcome: Outcome) -> str:
    """The end of the suite's report and the client's output."""
    report, _, client_output = outcome.output.partition("\n--- client stdout ---\n")
    return "\n".join(report.splitlines()[-20:] + client_output.splitlines())


def leftovers(homes: Path) -> list[str]:
    found = subproc.run(
        ["pgrep", "-f", str(homes)],
        capture_output=True,
        text=True,
        check=False,
    )
    return found.stdout.split()


def main() -> int:
    if len(sys.argv) == 3 and sys.argv[1] == "client":
        client(sys.argv[2])
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--scenario", action="append", default=[])
    parser.add_argument("--requirements", action="append", default=[])
    parser.add_argument("--spec-version")
    parser.add_argument("--timeout", type=int, default=60_000, help="ms per scenario")
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--no-baseline", action="store_true")
    parser.add_argument("--keep", action="store_true")
    options = parser.parse_args()
    runs: list[tuple[str, str | None, bool]] = [
        (name, options.spec_version, False) for name in options.scenario
    ]
    for revision in options.requirements:
        runs += [(name, revision, True) for name in required(revision)]
    if not runs:
        parser.error("name a --scenario or a --requirements revision")
    built = subproc.run(
        ["gleam", "build"],
        cwd=PACKAGE,
        capture_output=True,
        text=True,
        check=False,
    )
    if built.returncode != 0:
        print(built.stdout + built.stderr)
        return built.returncode
    scratch = Path(tempfile.mkdtemp(prefix="albedo-mcp-conformance-"))
    homes = scratch / "homes"
    homes.mkdir()
    os.environ[HOMES] = str(homes)
    os.environ["ALBEDO_NO_BROWSER"] = "1"
    # A closed terminal or a kill still reaches the cleanup below.
    for stop in (signal.SIGHUP, signal.SIGTERM):
        signal.signal(stop, lambda number, _frame: sys.exit(128 + number))
    verdicts: collections.Counter[str] = collections.Counter()
    try:
        with concurrent.futures.ThreadPoolExecutor(options.jobs) as pool:
            futures = [
                pool.submit(scenario_run, name, version, force, options, scratch)
                for name, version, force in runs
            ]
            for future in futures:
                outcome = future.result()
                verdicts[verdict(outcome)] += 1
                print(line(outcome), flush=True)
                if verdict(outcome) in ("FAIL", "STALE"):
                    print(textwrap.indent(why(outcome), "      "), flush=True)
        (scratch / "summary.json").write_text(
            json.dumps([outcome.__dict__ for outcome in (f.result() for f in futures)])
        )
    finally:
        left = leftovers(homes)
        if left:
            print(f"leftover client processes: {' '.join(left)}")
            verdicts["leftover"] += 1
        if options.keep:
            print(f"kept {scratch}")
        else:
            shutil.rmtree(scratch, ignore_errors=True)
    counts = ", ".join(f"{count} {name}" for name, count in sorted(verdicts.items()))
    print(f"{len(runs)} scenarios: {counts}")
    return 1 if verdicts.keys() & {"FAIL", "STALE", "leftover"} else 0


if __name__ == "__main__":
    sys.exit(main())
