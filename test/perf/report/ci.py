"""Run the replay gate once as perf-agent, render and publish, then exit with its status."""

import json
import os
from pathlib import Path
import subprocess
import tempfile

from isolation import IsolationError, Sandbox
from live import observe
from publish import SITE
from render import SCANNER, build, read_result, write_file

WISP = "github:WaveringAna/wisp.place-monorepo/c85fdc2ff4568018defcb05c08adfc527918144c#wispctl"


def measure(root, shared, sandbox):
    """Replay as perf-agent, then live when admitted; copy both results into root."""
    snapshot = subprocess.check_output(
        ["test/snapshot-daemon.sh", str(shared / "daemon")], text=True
    ).strip()
    commit = (
        os.environ.get("TANGLED_SHA")
        or subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
    )
    runner_env = {"ALBEDO_TEST_DAEMON": snapshot, "PERF_COMMIT": commit}
    output = sandbox.directory / "results.json"
    replay = sandbox.run(
        [
            "python3",
            "test/perf/run.py",
            "--mode",
            "replay",
            "--runs",
            "5",
            "--out",
            str(output),
            "--baseline",
            SITE + "/data/main/latest.json",
        ],
        runner_env,
        timeout=3600,
    )
    data = sandbox.read(output)
    if data is None:
        raise SystemExit(replay.returncode or 1)
    SCANNER.check(data, label="replay result")
    (root / "results.json").write_bytes(data)
    return replay.returncode, observe(root, sandbox, runner_env)


def main():
    os.environ["ALBEDO_NO_BROWSER"] = "1"
    subprocess.run(
        ["python3", "-m", "unittest", "discover", "-s", "test/perf", "-p", "*_test.py"],
        check=True,
    )
    for test in ("report_test.py", "gateway_test.py"):
        subprocess.run(["python3", f"test/perf/report/{test}"], check=True)
    subprocess.run(
        ["go", "-C", "cli", "build", "-o", "bin/albedo", "./cmd/albedo"], check=True
    )
    try:
        sandbox = Sandbox.open(protected_pids=(os.getpid(), os.getppid()))
    except IsolationError as error:
        # Fail closed: model-controlled code never runs beside this uid's secrets.
        raise SystemExit(f"perf isolation probe failed: {error}") from None
    with (
        tempfile.TemporaryDirectory(prefix="albedo-perf-ci-") as temporary,
        tempfile.TemporaryDirectory(prefix="albedo-perf-snapshot-") as snapshot,
    ):
        root, shared = Path(temporary), Path(snapshot)
        # perf-agent reads the snapshot; it holds compiled code only.
        shared.chmod(0o755)
        try:
            measurement, live_status = measure(root, shared, sandbox)
        finally:
            sandbox.close()
        result_path = root / "results.json"
        result = read_result(result_path)
        # Logs remain useful on fork PRs where no site can be published.
        print(json.dumps(result, indent=2), flush=True)
        site = root / "site"
        data = site / "data/runs" / f"{result['commit']}.json"
        data.parent.mkdir(parents=True)
        write_file(data, result_path.read_bytes())
        status_path = site / f"data/live-status/{result['commit']}.json"
        status_path.parent.mkdir(parents=True)
        write_file(status_path, live_status.read_bytes())
        live_result = root / "live.json"
        if live_result.exists():
            live_data = site / f"data/live/{result['commit']}.json"
            live_data.parent.mkdir(parents=True)
            write_file(live_data, live_result.read_bytes())
        build(site)
        publication = 0
        if os.environ.get("WISP_APP_PASSWORD"):
            publish_args = ["--live-status", str(live_status)]
            if live_result.exists():
                publish_args.extend(["--live", str(live_result)])
            publication = subprocess.run(
                [
                    "nix",
                    "shell",
                    WISP,
                    "-c",
                    "python3",
                    "test/perf/report/publish.py",
                    str(result_path),
                    *publish_args,
                ]
            ).returncode
        else:
            print("publish skipped: WISP_APP_PASSWORD is unset", flush=True)
        # Neither a successful deploy nor an unavailable publisher can hide red.
        raise SystemExit(measurement or (result["verdict"] != "pass") or publication)


if __name__ == "__main__":
    main()
