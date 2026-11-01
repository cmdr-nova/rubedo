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


ECHARTS = "https://cdn.jsdelivr.net/npm/echarts@6.1.0/dist/echarts.min.js"
# sha384 of dist/echarts.min.js from the npm tarball, checked against the
# registry's sha512 and against jsDelivr's copy (byte-identical).
ECHARTS_SRI = "sha384-C2iskrW/uPW46KzOjrvJIQo4YkV8lkD+QS0CrDN18IIPIpT/g2USu8bTP3nvmIAD"
HEADERS = (
    "metric (bytes)",
    "value",
    "baseline",
    "change",
    "noise (MAD)",
    "budget",
    "verdict",
)


def summary(result):
    """The numbers pages compare across runs, small enough for every record."""
    return {
        "gated": result["gated"],
        "scenarios": {
            name: {
                "memory": {m: v["median"] for m, v in scenario["memory"].items()},
                "wire": scenario["wire"],
            }
            for name, scenario in result["scenarios"].items()
        },
    }


def metric_rows(result):
    rows = []
    for name, metric in result["gated"].items():
        value, base = metric["value"], metric["baseline"]
        delta = "no baseline" if base is None else number(value - base)
        rows.append(
            (
                name,
                number(value),
                number(base),
                delta,
                number(metric["noise"]),
                number(metric["budget"]),
                metric["verdict"],
            )
        )
    return rows


def page(title, body, own=None):
    scripts = ""
    if own is not None:
        payload = json.dumps(own).replace("<", "\\u003c")
        scripts = (
            f'<script type="application/json" id="run">{payload}</script>'
            f'<script src="{ECHARTS}" integrity="{ECHARTS_SRI}" crossorigin="anonymous"></script>'
            '<script src="app.js"></script>'
        )
    return f"""<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>{esc(title)} · albedo perf</title><link rel="stylesheet" href="style.css">
</head><body><main><nav><span>albedo / performance</span>
<span>memory + HTTP wire bytes</span></nav><h1>{esc(title)}</h1>{body}
<footer>lower is better · memory: median of fresh homes, noise: median absolute deviation · wire: exact HTTP bytes<br>
replay uses recorded bonsai responses. live runs do not gate. comparisons and trends load from the atproto records at view time.</footer></main>{scripts}</body></html>"""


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


def run_page(result, live, live_status, own):
    commit = result["commit"]
    body = f'<p class="meta">{esc(commit)}<br>{esc(result["event"])} · {esc(result["ref"])} · {esc(result["verdict"])}</p>'
    body += f"<p>baseline: {esc(result['base_commit'] or 'none; budgets only')}</p>"
    runner = result["runner"]
    body += f'<p class="meta">{esc(runner["cpus"])} CPUs · {number(runner["memory_mib"])} MiB · {esc(runner["kernel"])}</p>'
    body += "<h2>01 / replay gate</h2>" + table(HEADERS, metric_rows(result))
    body += (
        '<h2>02 / compare</h2><p class="status" id="records-status">Loading runs from the atproto records.</p>'
        '<label class="picker">compare with <select id="compare" disabled></select></label>'
        '<div id="compare-table"></div>'
        "<noscript><p>Comparison needs JavaScript; the tables below are static.</p></noscript>"
    )
    body += (
        "<h2>03 / main trends</h2><p>Every main push recorded so far, in commit order. "
        "Dashed lines show this run's budgets; drag or pinch to zoom.</p>"
        '<div class="charts" id="trends"></div>'
    )
    body += "<h2>04 / recordings</h2>" + recording_summary(result)
    body += "<h2>05 / scenarios</h2>"
    for name, scenario in result["scenarios"].items():
        body += f"<h3>{esc(name)} <small>{scenario['runs']} runs</small></h3>"
        body += table(
            ("memory metric (bytes)", "median", "noise (MAD)"),
            [
                (m, number(v["median"]), number(v["mad"]))
                for m, v in scenario["memory"].items()
            ],
        )
        body += table(
            ("wire metric (bytes)", "value"),
            [(m, number(v)) for m, v in scenario["wire"].items()],
        )
    body += "<h2>06 / provider requests</h2><p>Recorded replay requests, grouped by scenario. Each row is one HTTP exchange.</p>"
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
                r["turn"],
                number(r["sent"]),
                number(r["received"]),
                number(r["prompt_tokens"]),
                number(r["cached_tokens"]),
            )
            for name, scenario in result["scenarios"].items()
            for r in scenario["requests"]
        ],
    )
    body += "<h2>07 / live vs replay</h2>"
    if live_status:
        body += f"<p>live {esc(live_status['status'])}: {esc(live_status['reason'])} · {esc(live_status['provider'])} / {esc(live_status['model'])}</p>"
    if live is None and not live_status:
        body += "<p>Live data unavailable. The replay gate is unchanged.</p>"
    if live is not None:
        body += f"<p>live provider: {esc(live.get('provider', 'unspecified'))} · model: {esc(live.get('model', 'unspecified'))}. Replay: bonsai recording.</p>"
        other = live["scenarios"]
        body += table(
            ("scenario", "wire metric (bytes)", "replay", "live"),
            [
                (name, m, number(v), number(other.get(name, {}).get("wire", {}).get(m)))
                for name, scenario in result["scenarios"].items()
                for m, v in scenario["wire"].items()
            ],
        )
        body += table(
            ("scenario", "memory metric (bytes)", "replay median", "live median"),
            [
                (
                    name,
                    m,
                    number(v["median"]),
                    number(
                        other.get(name, {}).get("memory", {}).get(m, {}).get("median")
                    ),
                )
                for name, scenario in result["scenarios"].items()
                for m, v in scenario["memory"].items()
            ],
        )
        body += table(
            ("scenario", "replay wall ms (median)", "live wall ms (median)"),
            [
                (
                    name,
                    number(scenario["wall_ms"].get("median")),
                    number(other.get(name, {}).get("wall_ms", {}).get("median")),
                )
                for name, scenario in result["scenarios"].items()
            ],
        )
        body += '<p><a href="data/live.json">live source JSON</a></p>'
    body += '<p><a href="data/run.json">replay source JSON</a></p>'
    return page(f"run {commit[:10]}", body, own)


def build_run_site(directory, result, live, live_status, own):
    """Write one run's immutable site: its page, its data and its assets."""
    directory = Path(directory)
    (directory / "data").mkdir(parents=True, exist_ok=True)
    SCANNER.write_json(directory / "data/run.json", result)
    if live is not None:
        SCANNER.write_json(directory / "data/live.json", live)
    if live_status is not None:
        SCANNER.write_json(directory / "data/live-status.json", live_status)
    own = {
        **own,
        "commit": result["commit"],
        "baseCommit": result["base_commit"],
        "summary": summary(result),
    }
    write_file(directory / "index.html", run_page(result, live, live_status, own))
    for asset in ("style.css", "app.js"):
        write_file(directory / asset, Path(__file__).with_name(asset).read_bytes())


if __name__ == "__main__":
    from records import COLLECTION, DID

    parser = argparse.ArgumentParser(
        description="Render one run's site for a local preview."
    )
    parser.add_argument("site", type=Path)
    parser.add_argument("result", type=Path)
    parser.add_argument("--live", type=Path)
    parser.add_argument("--live-status", type=Path)
    parser.add_argument("--did", default=DID, help="repo to read runs from")
    parser.add_argument("--pds", help="PDS used when the DID does not resolve")
    args = parser.parse_args()
    result = read_result(args.result)
    build_run_site(
        args.site,
        result,
        read_result(args.live) if args.live else None,
        json.loads(args.live_status.read_text()) if args.live_status else None,
        {
            "did": args.did,
            "collection": COLLECTION,
            "rkey": result["commit"],
            "pds": args.pds,
        },
    )
