"""Publish one run: its record in okami.mom's repo, then its own site, once.

No site is ever redeployed. The record (rkey = commit sha) is the store; every
run's page reads all records at view time, so nothing is lost when runs race.
"""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import urllib.error

from records import COLLECTION, DID, Repo, http, site_url
from render import SCANNER, build_run_site, read_result, summary


def committed_at(commit):
    return subprocess.check_output(
        ["git", "show", "-s", "--format=%cI", commit], text=True
    ).strip()


def deploy(directory, site, password):
    try:
        deployment = subprocess.run(
            [
                "wispctl",
                "deploy",
                "okami.mom",
                "--path",
                str(directory),
                "--site",
                site,
                "--password",
                password,
                "--yes",
                "--quiet",
            ],
            timeout=600,
        )
    except subprocess.TimeoutExpired:
        raise RuntimeError("wisp deploy timed out") from None
    if deployment.returncode:
        raise RuntimeError(f"wisp deploy exited {deployment.returncode}")


def publish(result_path, live_path=None, live_status_path=None):
    """Record and deploy one run; return its site URL."""
    password = os.environ["WISP_APP_PASSWORD"]
    result = read_result(result_path)
    if result["mode"] != "replay":
        raise ValueError("a run is published from its replay result")
    if not result["gated"]:
        raise ValueError("an unfinished replay has no gated numbers to publish")
    live = read_result(live_path) if live_path else None
    if live and live["commit"] != result["commit"]:
        raise ValueError("live result must belong to the replay commit")
    live_status = (
        json.loads(Path(live_status_path).read_text()) if live_status_path else None
    )
    SCANNER.check(live_status, label="live status")
    repo = Repo(password)
    blobs = {"result": repo.upload(Path(result_path).read_bytes())}
    if live_path:
        blobs["live"] = repo.upload(Path(live_path).read_bytes())

    created = (
        datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")
    )

    def value(_rkey, site):
        record = {
            "commit": result["commit"],
            "baseCommit": result["base_commit"] or "",
            "event": result["event"],
            "ref": result["ref"],
            "verdict": result["verdict"],
            "site": site,
            "committedAt": committed_at(result["commit"]),
            "createdAt": created,
            # atproto records have no floats: numbers travel as JSON text.
            "summary": json.dumps(summary(result), separators=(",", ":")),
            "liveStatus": json.dumps(live_status or {}, separators=(",", ":")),
            **blobs,
        }
        SCANNER.check(record, label="run record")
        return record

    rkey, site = repo.claim(result["commit"], value)
    with tempfile.TemporaryDirectory(prefix="albedo-perf-site-") as scratch:
        own = {
            "did": DID,
            "collection": COLLECTION,
            "rkey": rkey,
            "pds": repo.endpoint,
            "createdAt": created,
        }
        build_run_site(scratch, result, live, live_status, own)
        try:
            deploy(scratch, site, password)
        except RuntimeError:
            # An unreachable site must not stay listed as a published run.
            repo.delete(rkey)
            raise
        expected = json.loads((Path(scratch) / "data/run.json").read_text())
    url = site_url(site)
    published = None
    # A new site can take a few seconds to be served; this reads, never redeploys.
    for _ in range(24):
        try:
            published = json.loads(http(url + "data/run.json"))
            break
        except urllib.error.HTTPError as error:
            # 404 and 5xx both mean the new site is not served yet.
            if error.code != 404 and error.code < 500:
                raise RuntimeError(
                    f"{url} answered HTTP {error.code} after deploy"
                ) from None
            time.sleep(5)
    if published is None:
        raise RuntimeError(f"{url} was not served within two minutes of the deploy")
    if published != expected:
        raise RuntimeError(f"{url} does not serve this run")
    print(f"perf report: {url}", flush=True)
    return url


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("result", type=Path)
    parser.add_argument("--live", type=Path)
    parser.add_argument("--live-status", type=Path)
    args = parser.parse_args()
    publish(args.result, args.live, args.live_status)
