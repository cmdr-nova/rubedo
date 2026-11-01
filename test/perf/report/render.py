"""Render schema-v1 performance results without recomputing measurements."""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import html
import json
from pathlib import Path
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from safety import SecretScanner  # noqa: E402

SCANNER = SecretScanner()


def write_file(path, content):
    SCANNER.check(content, label=str(path))
    if isinstance(content, bytes):
        Path(path).write_bytes(content)
    else:
        Path(path).write_text(content)


def read_result(path):
    content = Path(path).read_text()
    SCANNER.check(content, label=str(path))
    result = json.loads(content)
    if result["schema"] != 1 or result["mode"] not in ("live", "replay"):
        raise ValueError(f"unsupported performance result: {path}")
    if not re.fullmatch(r"[0-9a-f]{40}", result["commit"]):
        raise ValueError("commit must be a full lowercase SHA")
    return result


def esc(value):
    return html.escape(str(value), quote=True)


def number(value):
    return "—" if value is None else f"{value:,.2f}".rstrip("0").rstrip(".")


def table(headers, rows):
    head = "".join(f"<th>{esc(h)}</th>" for h in headers)
    body = "".join(
        "<tr>"
        + "".join(
            f'<td data-label="{esc(h)}">{esc(v)}</td>'
            for h, v in zip(headers, row, strict=True)
        )
        + "</tr>"
        for row in rows
    )
    return f"<table><thead><tr>{head}</tr></thead><tbody>{body}</tbody></table>"


def metric_rows(result, older=None):
    rows = []
    for name, metric in result["gated"].items():
        value, base = metric["value"], metric["baseline"]
        delta = "no baseline" if base is None else number(value - base)
        old = (older or {}).get("gated", {}).get(name, {}).get("value")
        creep = "—" if old is None else number(value - old)
        rows.append(
            (
                name,
                number(value),
                number(base),
                delta,
                number(metric["noise"]),
                number(metric["budget"]),
                creep,
                metric["verdict"],
            )
        )
    return rows


HEADERS = (
    "metric (bytes)",
    "value",
    "baseline",
    "change",
    "noise (MAD)",
    "budget",
    "30 commits",
    "verdict",
)


def page(title, body, root="./", chart_data=None):
    charts = ""
    if chart_data:
        payload = json.dumps(chart_data).replace("<", "\\u003c")
        charts = f'<script type="application/json" id="trends">{payload}</script>'
        charts += '<script src="https://cdn.jsdelivr.net/npm/echarts@5.6.0/dist/echarts.min.js"></script>'
        charts += f'<script src="{root}charts.js"></script>'
    return f"""<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>{esc(title)} · albedo perf</title><link rel="stylesheet" href="{root}style.css">
</head><body><main><nav><a href="{root}index.html">albedo / performance</a>
<span>memory + HTTP wire bytes</span></nav><h1>{esc(title)}</h1>{body}
<footer>lower is better · memory: median of fresh homes, noise: median absolute deviation · wire: exact HTTP bytes<br>
replay uses recorded bonsai responses. live runs do not gate.</footer></main>{charts}</body></html>"""


def recording_summary(result):
    rows = []
    stale = []
    now = datetime.now(timezone.utc)
    for name, scenario in result["scenarios"].items():
        recording = scenario.get("recordings")
        if not recording:
            continue
        recorded_at = recording["recorded_at"]
        stamp = datetime.fromisoformat(recorded_at.replace("Z", "+00:00"))
        age = max(0, (now - stamp).days)
        changed = recording["stale_turns"]
        rows.append(
            (
                name,
                recording["model"],
                recorded_at,
                f"{age} days",
                "recordings stale" if changed else "current",
            )
        )
        stale.extend(
            (name, item["turn"], ", ".join(item["changed"])) for item in changed
        )
    marker = (
        '<p class="stale">recordings stale: request shapes changed; refresh the bonsai recordings locally.</p>'
        if stale
        else ""
    )
    body = (
        marker
        + table(
            ("scenario", "recorded model", "recorded at (UTC)", "age", "status"), rows
        )
        if rows
        else "<p>Recording age unavailable in this result.</p>"
    )
    if stale:
        body += table(("scenario", "request", "changed"), stale)
    return body


def run_page(result, live, older, live_status=None):
    commit = result["commit"]
    body = f'<p class="meta">{esc(commit)}<br>{esc(result["event"])} · {esc(result["ref"])} · {esc(result["verdict"])}</p>'
    body += f"<p>baseline: {esc(result['base_commit'] or 'none; budgets only')}</p>"
    runner = result["runner"]
    body += f'<p class="meta">{esc(runner["cpus"])} CPUs · {esc(runner["memory_mib"])} MiB · {esc(runner["kernel"])}</p>'
    body += "<h2>01 / replay gate</h2>" + table(HEADERS, metric_rows(result, older))
    body += "<h2>02 / recordings</h2>" + recording_summary(result)
    body += "<h2>03 / scenarios</h2>"
    for name, scenario in result["scenarios"].items():
        body += f"<h3>{esc(name)} <small>{scenario['runs']} runs</small></h3>"
        body += table(
            ("memory metric (bytes)", "median", "noise (MAD)"),
            [
                (metric, number(values["median"]), number(values["mad"]))
                for metric, values in scenario["memory"].items()
            ],
        )
        body += table(
            ("wire metric (bytes)", "value"),
            [(metric, number(value)) for metric, value in scenario["wire"].items()],
        )
    body += "<h2>04 / provider requests</h2><p>Recorded replay requests, grouped by scenario. Each row is one HTTP exchange.</p>"
    body += table(
        (
            "scenario",
            "turn",
            "sent (bytes)",
            "received (bytes)",
            "prompt tokens",
            "cached tokens",
        ),
        [
            (
                name,
                request["turn"],
                number(request["sent"]),
                number(request["received"]),
                number(request["prompt_tokens"]),
                number(request["cached_tokens"]),
            )
            for name, scenario in result["scenarios"].items()
            for request in scenario["requests"]
        ],
    )
    body += "<h2>05 / live vs replay</h2>"
    if live_status:
        body += f"<p>live {esc(live_status['status'])}: {esc(live_status['reason'])} · {esc(live_status['provider'])} / {esc(live_status['model'])}</p>"
    if live is None:
        if not live_status:
            body += "<p>Live data unavailable. The replay gate is unchanged.</p>"
    else:
        body += f"<p>live provider: {esc(live.get('provider', 'unspecified'))} · model: {esc(live.get('model', 'unspecified'))}. Replay: bonsai recording.</p>"
        rows = []
        for name, scenario in result["scenarios"].items():
            other = live["scenarios"].get(name)
            if other is None:
                continue
            for metric, value in scenario["wire"].items():
                rows.append(
                    (name, metric, number(value), number(other["wire"].get(metric)))
                )
        body += table(("scenario", "wire metric (bytes)", "replay", "live"), rows)
        body += table(
            ("scenario", "memory metric (bytes)", "replay median", "live median"),
            [
                (
                    name,
                    metric,
                    number(values["median"]),
                    number(
                        live["scenarios"]
                        .get(name, {})
                        .get("memory", {})
                        .get(metric, {})
                        .get("median")
                    ),
                )
                for name, scenario in result["scenarios"].items()
                for metric, values in scenario["memory"].items()
            ],
        )
        body += "<p>Wall times (ms): replay and live summary statistics.</p>"
        body += table(
            ("scenario", "replay", "live"),
            [
                (
                    name,
                    json.dumps(scenario["wall_ms"], sort_keys=True),
                    json.dumps(
                        live["scenarios"].get(name, {}).get("wall_ms", {}),
                        sort_keys=True,
                    ),
                )
                for name, scenario in result["scenarios"].items()
            ],
        )
        body += f'<p><a href="../../data/live/{commit}.json">live source JSON</a></p>'
    body += f'<p><a href="../../data/runs/{commit}.json">replay source JSON</a></p>'
    return page(f"run {commit[:10]}", body, "../../")


def build(site):
    site = Path(site)
    history_path = site / "data/main/history.json"
    history = json.loads(history_path.read_text()) if history_path.exists() else []
    SCANNER.check(history, label="main history")
    positions = {item["commit"]: i for i, item in enumerate(history)}
    runs = []
    for result_path in sorted((site / "data/runs").glob("*.json")):
        result = read_result(result_path)
        sha = result["commit"]
        if result_path.stem != sha:
            raise ValueError("run filename must match its commit")
        runs.append((sha, result["ref"], result["verdict"]))
        live_path = site / f"data/live/{sha}.json"
        live = read_result(live_path) if live_path.exists() else None
        position = positions.get(sha)
        older = (
            history[position - 30] if position is not None and position >= 30 else None
        )
        directory = site / "runs" / sha
        directory.mkdir(parents=True, exist_ok=True)
        status_path = site / f"data/live-status/{sha}.json"
        status = json.loads(status_path.read_text()) if status_path.exists() else None
        write_file(directory / "index.html", run_page(result, live, older, status))
    latest_path = site / "data/main/latest.json"
    body = '<p class="lede">Retained memory and HTTP traffic on common tasks. Replay gates regressions; fixed budgets limit cumulative growth.</p>'
    charts = {}
    if latest_path.exists():
        latest = read_result(latest_path)
        body += f'<p class="meta">main · {esc(latest["commit"][:10])} · {esc(latest["verdict"])}</p>'
        body += '<h2>01 / main trends</h2><p>Up to 90 main commits. Dashed lines show committed budgets. Values are bytes; slopes are bytes per session or turn.</p><div class="charts">'
        for i, name in enumerate(latest["gated"]):
            chart = f"chart-{i}"
            body += f'<section><h3>{esc(name)}</h3><div class="chart" id="{chart}" role="img" aria-label="{esc(name)} trend"></div></section>'
            charts[chart] = {
                "labels": [r["commit"][:8] for r in history[-90:]],
                "values": [
                    r["gated"].get(name, {}).get("value") for r in history[-90:]
                ],
                "budgets": [
                    r["gated"].get(name, {}).get("budget") for r in history[-90:]
                ],
            }
        body += "</div><h2>02 / latest main</h2>"
        body += table(
            HEADERS, metric_rows(latest, history[-31] if len(history) >= 31 else None)
        )
        body += f'<p><a href="runs/{latest["commit"]}/">full main run</a></p>'
        body += "<h2>03 / latest recordings</h2>" + recording_summary(latest)
    else:
        body += '<p class="empty">No main baseline published yet. Branch runs are listed below; no branch run advances the main baseline.</p>'
    body += '<h2>04 / published runs</h2><ul class="runs">'
    for sha, ref, verdict in reversed(runs):
        body += f'<li><a href="runs/{sha}/">{sha[:10]}</a><span>{esc(ref)} · {esc(verdict)}</span></li>'
    body += "</ul>"
    site.mkdir(parents=True, exist_ok=True)
    write_file(site / "index.html", page("albedo performance", body, chart_data=charts))
    for asset in ("style.css", "charts.js"):
        write_file(site / asset, Path(__file__).with_name(asset).read_bytes())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("site", type=Path)
    build(parser.parse_args().site)
