"""Merge a measured run into the public site; retry publication, never measurement."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import urllib.error
import urllib.request

from render import SCANNER, build, read_result, write_file

SITE = "https://sites.wisp.place/okami.mom/albedo-perf"


def fetch(url):
    request = urllib.request.Request(url, headers={"Cache-Control": "no-cache"})
    with urllib.request.urlopen(request, timeout=45) as response:
        return response.read()


def pull(directory):
    command = [
        "wispctl",
        "pull",
        "okami.mom",
        "--site",
        "albedo-perf",
        "--path",
        str(directory),
        "--quiet",
    ]
    result = subprocess.run(command, capture_output=True, text=True, timeout=300)
    if result.returncode == 0:
        return
    # Only an absent public site permits the first deploy to start empty.
    try:
        fetch(SITE + "/index.html")
    except urllib.error.HTTPError as error:
        if error.code == 404:
            return
        raise
    raise RuntimeError("site pull failed; refusing to replace existing site")


def main_history(directory, result):
    path = directory / "data/main/history.json"
    history = json.loads(path.read_text()) if path.exists() else []
    by_commit = {item["commit"]: item for item in history}
    by_commit[result["commit"]] = {"commit": result["commit"], "gated": result["gated"]}
    # A slower main pipeline must not replace a newer main baseline. Fetch full
    # ancestry once, outside measurement, and order only first-parent commits.
    shallow = (
        subprocess.check_output(
            ["git", "rev-parse", "--is-shallow-repository"], text=True
        ).strip()
        == "true"
    )
    command = ["git", "fetch", "origin", "main"]
    if shallow:
        command.append("--unshallow")
    subprocess.run(command, check=True, timeout=180)
    commits = subprocess.check_output(
        ["git", "rev-list", "--first-parent", "--reverse", "origin/main"], text=True
    ).splitlines()
    if result["commit"] not in commits:
        raise ValueError("main publication commit is not on origin/main")
    history = [by_commit[sha] for sha in commits if sha in by_commit]
    path.parent.mkdir(parents=True, exist_ok=True)
    SCANNER.write_json(path, history)
    latest = directory / f"data/runs/{history[-1]['commit']}.json"
    write_file(path.parent / "latest.json", latest.read_bytes())


def publish(result_path, live_path=None, live_status_path=None):
    if not os.environ.get("WISP_APP_PASSWORD"):
        print("publish skipped: WISP_APP_PASSWORD is unset")
        return
    result = read_result(result_path)
    live = read_result(live_path) if live_path else None
    if live and (live["commit"] != result["commit"] or live["mode"] != "live"):
        raise ValueError("live result must belong to the replay commit")
    if result["mode"] != "replay":
        raise ValueError("only replay results advance the report")
    main = result["event"] == "push" and result["ref"] in ("main", "refs/heads/main")
    with tempfile.TemporaryDirectory(prefix="albedo-perf-publish-") as scratch:
        directory = Path(scratch) / "site"
        for attempt in range(3):
            if directory.exists():
                shutil.rmtree(directory)
            directory.mkdir()
            pull(directory)
            for existing in directory.rglob("*"):
                if existing.is_file():
                    SCANNER.check(existing.read_bytes(), label="pulled site file")
            for mode, item in (("runs", result), ("live", live)):
                if item is None:
                    continue
                path = directory / f"data/{mode}/{result['commit']}.json"
                path.parent.mkdir(parents=True, exist_ok=True)
                SCANNER.write_json(path, item)
            if live_status_path:
                path = directory / f"data/live-status/{result['commit']}.json"
                path.parent.mkdir(parents=True, exist_ok=True)
                write_file(path, Path(live_status_path).read_bytes())
            if main:
                main_history(directory, result)
            build(directory)
            try:
                deployment = subprocess.run(
                    [
                        "wispctl",
                        "deploy",
                        "okami.mom",
                        "--path",
                        str(directory),
                        "--site",
                        "albedo-perf",
                        "--password",
                        os.environ["WISP_APP_PASSWORD"],
                        "--yes",
                        "--quiet",
                    ],
                    timeout=600,
                )
            except subprocess.TimeoutExpired:
                raise RuntimeError("wisp deploy timed out") from None
            if deployment.returncode:
                raise RuntimeError(f"wisp deploy exited {deployment.returncode}")
            expected = directory / f"data/runs/{result['commit']}.json"
            try:
                actual = json.loads(
                    fetch(
                        SITE + f"/data/runs/{result['commit']}.json?t={time.time_ns()}"
                    )
                )
                if actual == json.loads(expected.read_text()):
                    print(f"published {SITE}/runs/{result['commit']}/")
                    return
            except urllib.error.HTTPError as error:
                if error.code != 404:
                    raise
            print(
                f"publication verification missed run; merging again ({attempt + 1}/3)"
            )
        raise RuntimeError("publication lost to concurrent deploys after three merges")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("result", type=Path)
    parser.add_argument("--live", type=Path)
    parser.add_argument("--live-status", type=Path)
    args = parser.parse_args()
    publish(args.result, args.live, args.live_status)
