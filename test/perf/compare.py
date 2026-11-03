"""Apply committed absolute budgets and last-main regression limits to results."""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import tomllib
from urllib.request import urlopen
from urllib.error import HTTPError
from safety import SecretScanner


def load(source):
    if str(source).startswith("https://"):
        try:
            with urlopen(str(source), timeout=30) as response:
                return json.load(response)
        except HTTPError as error:
            if error.code == 404:
                return None
            raise
    return json.loads(Path(source).read_text())


def accept_line(name, commit, value):
    """The test/perf/accepted.toml line that makes this measurement the baseline."""
    return f'{name}.{commit} = {{ value = {value!r}, reason = "why this is expected" }}'


def compare(result, baseline=None, budgets=None):
    limits = budgets or tomllib.loads(
        Path(__file__).with_name("budgets.toml").read_text()
    )
    old_metrics = baseline.get("gated", {}) if baseline else {}
    failed = False
    for name, metric in result["gated"].items():
        rule = limits["metrics"][name]
        value = metric["value"]
        old = old_metrics.get(name)
        previous = old["value"] if old else None
        metric.update(baseline=previous, budget=rule["ceiling"], verdict="pass")
        if old and "commit" in old:
            metric["base_commit"] = old["commit"]
        if value > rule["ceiling"]:
            metric["verdict"] = "over_budget"
        elif old is not None and previous is not None:
            if rule["kind"] == "bytes":
                tolerance = abs(previous) * 0.01
            elif rule["kind"] == "disk":
                # Page counts, not allocator steps: no 5% share, or 10 KB more
                # per 450 KB turn would pass.
                tolerance = max(old["noise"] * 3, rule["floor"])
            else:
                # The baseline's noise, not this run's: the deliberate leak
                # raised per-turn BEAM MAD from 1.5 KB to 11 KB, which would
                # have widened its own margin past the leak.
                tolerance = max(old["noise"] * 3, abs(previous) * 0.05, rule["floor"])
            if value > previous + tolerance:
                metric["verdict"] = "regressed"
                metric["accept"] = accept_line(name, result["commit"], value)
            elif value < previous - tolerance:
                metric["verdict"] = "improved"
        failed |= metric["verdict"] in ("regressed", "over_budget")
    result["base_commit"] = baseline["commit"] if baseline else None
    result["verdict"] = "fail" if failed and result["mode"] == "replay" else "pass"
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("results", type=Path)
    parser.add_argument("--baseline")
    parser.add_argument(
        "--budgets", type=Path, default=Path(__file__).with_name("budgets.toml")
    )
    args = parser.parse_args()
    result = load(args.results)
    compare(
        result,
        load(args.baseline) if args.baseline else None,
        tomllib.loads(args.budgets.read_text()),
    )
    SecretScanner().write_json(args.results, result)
    for name, metric in result["gated"].items():
        print(
            f"{name}: {metric['value']:.1f} {metric['verdict']} (baseline {metric['baseline']}, budget {metric['budget']})"
        )
    return int(result["verdict"] == "fail")


if __name__ == "__main__":
    raise SystemExit(main())
