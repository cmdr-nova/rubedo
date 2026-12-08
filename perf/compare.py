"""Apply committed absolute budgets and last-main regression limits to results."""

import argparse
import json
import tomllib
from pathlib import Path
from typing import Any
from urllib.error import HTTPError
from urllib.request import urlopen

from safety import SecretScanner


def load(source: str | Path) -> Any:
    url = str(source)
    if url.startswith("https://"):
        try:
            with urlopen(url, timeout=30) as response:  # noqa: S310  # https only
                return json.load(response)
        except HTTPError as error:
            if error.code == 404:
                return None
            raise
    return json.loads(Path(source).read_text(encoding="utf-8"))


def accept_line(name: str, commit: str, value: float) -> str:
    """The perf/accepted.toml line that makes this measurement the baseline."""
    return f'{name}.{commit} = {{ value = {value!r}, reason = "why this is expected" }}'


def load_budgets() -> dict[str, Any]:
    return tomllib.loads(Path(__file__).with_name("budgets.toml").read_text())


def required_metrics(budgets: dict[str, Any]) -> set[str]:
    return {name for names in budgets["required"].values() for name in names}


def _regression_tolerance(
    rule: dict[str, Any], old: dict[str, Any], previous: float
) -> float:
    if rule["kind"] == "bytes":
        return abs(previous) * 0.01
    if rule["kind"] == "disk":
        # Page counts, not allocator steps: no percentage share.
        return max(old["noise"] * 3, rule["floor"])
    # Candidate noise must never widen its own margin.
    return max(old["noise"] * 3, abs(previous) * 0.05, rule["floor"])


def _metric_verdict(
    name: str,
    value: float,
    *,
    ceiling: float,
    previous: float | None,
    tolerance: float | None,
    commit: str,
    advisory_drift: bool,
) -> tuple[str, str | None]:
    if value > ceiling:
        return "over_budget", None
    if tolerance is not None and previous is not None:
        if value > previous + tolerance:
            accept = None if advisory_drift else accept_line(name, commit, value)
            return "regressed", accept
        if value < previous - tolerance:
            return "improved", None
    return "pass", None


def compare(
    result: dict[str, Any],
    baseline: dict[str, Any] | None = None,
    budgets: dict[str, Any] | None = None,
) -> dict[str, Any]:
    limits = budgets or load_budgets()
    blocking = required_metrics(limits) if "required" in limits else limits["metrics"]
    old_metrics = baseline.get("gated", {}) if baseline else {}
    advisory_drift = bool(limits.get("advisory_drift", False))
    failed = False
    for name, metric in result["gated"].items():
        rule = limits["metrics"][name]
        value = metric["value"]
        old = old_metrics.get(name)
        metric.pop("baseline_skipped", None)
        if old is not None and old.get("measurement", "legacy") != metric.get(
            "measurement", "legacy"
        ):
            metric["baseline_skipped"] = (
                f"measurement changed from {old.get('measurement', 'legacy')}"
                f" to {metric.get('measurement', 'legacy')}"
            )
            old = None
        previous = old["value"] if old else None
        for field in ("accept", "base_commit", "regression_limit"):
            metric.pop(field, None)
        metric.update(baseline=previous, budget=rule["ceiling"], verdict="pass")
        metric["comparison"] = rule.get("comparison", "regression")
        if metric["comparison"] not in ("absolute", "regression"):
            raise ValueError(
                f"unknown comparison policy for {name}: {metric['comparison']}"
            )
        if old and "commit" in old:
            metric["base_commit"] = old["commit"]
        tolerance = None
        if (
            metric["comparison"] == "regression"
            and old is not None
            and previous is not None
        ):
            tolerance = _regression_tolerance(rule, old, previous)
            metric["regression_limit"] = previous + tolerance
        verdict, accept = _metric_verdict(
            name,
            value,
            ceiling=rule["ceiling"],
            previous=previous,
            tolerance=tolerance,
            commit=result["commit"],
            advisory_drift=advisory_drift,
        )
        metric["verdict"] = verdict
        if accept is not None:
            metric["accept"] = accept
        metric["advisory"] = name not in blocking or (
            metric["verdict"] == "regressed" and advisory_drift
        )
        failed |= not metric["advisory"] and metric["verdict"] in (
            "regressed",
            "over_budget",
        )
    result["base_commit"] = baseline["commit"] if baseline else None
    result["verdict"] = "fail" if failed else "pass"
    if result.get("pending") or result.get("errors"):
        result["verdict"] = "incomplete"
    return result


def print_summary(result: dict[str, Any]) -> None:
    """Keep the verdict and its limits ahead of potentially truncated raw logs."""
    print(f"performance verdict: {result['verdict']}", flush=True)
    for name, error in result.get("errors", {}).items():
        print(f"{name}: measurement incomplete ({error})", flush=True)
    if result.get("pending"):
        print(f"unfinished scenarios: {', '.join(result['pending'])}", flush=True)
    for name, metric in result["gated"].items():
        limits = f"ceiling {metric['budget']:.1f}"
        if metric.get("regression_limit") is not None:
            limits += (
                f", regression limit {metric['regression_limit']:.1f}"
                f", baseline {metric['baseline']:.1f}"
                f" from {metric.get('base_commit') or result.get('base_commit')}"
            )
        elif metric.get("comparison") == "absolute":
            limits += ", absolute only"
        if metric.get("advisory"):
            limits += ", advisory"
        print(
            f"{name}: {metric['value']:.1f} {metric['verdict']} ({limits})",
            flush=True,
        )
        if "baseline_skipped" in metric:
            print(f"  baseline skipped: {metric['baseline_skipped']}", flush=True)
        if metric["verdict"] == "over_budget":
            print(
                (
                    "  review the ceiling in perf/budgets.toml; baseline acceptance "
                    "cannot clear it"
                ),
                flush=True,
            )
        elif "accept" in metric:
            print(
                f"  to accept in perf/accepted.toml after review: {metric['accept']}",
                flush=True,
            )


def main() -> int:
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
    print_summary(result)
    return int(result["verdict"] != "pass")


if __name__ == "__main__":
    raise SystemExit(main())
