"""Publish runs to okami.mom's repo: a replay run with its own site, or a live run.

No site is ever redeployed. Records (rkey = commit sha) are the store; every
run's page reads them at view time, so nothing is lost when runs race and a
live run recorded after the site was deployed still shows on it.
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

from records import COLLECTION, DID, LIVE_COLLECTION, Repo, http, site_url
from render import SCANNER, build_run_site, read_result, summary, timeline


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


def now():
    return (
        datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")
    )


def publish(result_path):
    """Record and deploy one replay run; return its site URL."""
    password = os.environ["WISP_APP_PASSWORD"]
    result = read_result(result_path)
    if result["mode"] != "replay":
        raise ValueError("a run is published from its replay result")
    if not result["gated"]:
        raise ValueError("an unfinished replay has no gated numbers to publish")
    repo = Repo(password)
    blobs = {"result": repo.upload(Path(result_path).read_bytes())}
    created = now()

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
        build_run_site(scratch, result, own)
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


def publish_live(status_path, live_path, commit, ref, event):
    """Record one live run, or why it did not run; it never gets a site."""
    status = json.loads(Path(status_path).read_text())
    SCANNER.check(status, label="live status")
    live = read_result(live_path) if live_path else None
    if live and live["commit"] != commit:
        raise ValueError("live result belongs to another commit")
    repo = Repo(os.environ["WISP_APP_PASSWORD"])
    blobs = {"result": repo.upload(Path(live_path).read_bytes())} if live else {}

    def value(_rkey, _site):
        record = {
            "commit": commit,
            "ref": ref,
            "event": event,
            "createdAt": now(),
            "status": json.dumps(status, separators=(",", ":")),
            # What the run pages draw, so they need not fetch the blob.
            "scenarios": json.dumps(
                {n: timeline(s) for n, s in live["scenarios"].items()} if live else {},
                separators=(",", ":"),
            ),
            **blobs,
        }
        SCANNER.check(record, label="live record")
        return record

    rkey, _ = repo.claim(commit, value, collection=LIVE_COLLECTION)
    print(f"live record: at://{DID}/{LIVE_COLLECTION}/{rkey}", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(dest="mode", required=True)
    replay = modes.add_parser("replay", help="record a replay run and deploy its site")
    replay.add_argument("result", type=Path)
    live = modes.add_parser("live", help="record a live run or why it was skipped")
    live.add_argument("status", type=Path)
    live.add_argument("--result", type=Path)
    live.add_argument("--commit", required=True)
    live.add_argument("--ref", required=True)
    live.add_argument("--event", required=True)
    args = parser.parse_args()
    if args.mode == "replay":
        publish(args.result)
    else:
        publish_live(args.status, args.result, args.commit, args.ref, args.event)
