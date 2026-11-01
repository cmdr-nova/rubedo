"""Run the replay gate once as perf-agent, render and publish, then exit with its status."""

import json
import os
from pathlib import Path
import subprocess
import tempfile

from isolation import IsolationError, Sandbox
from live import observe
from records import Repo, is_main_push
from render import SCANNER, build_run_site, read_result

SHARED_ROOT = "/dev/shm" if Path("/dev/shm").is_dir() else "/tmp"
WISP = "github:WaveringAna/wisp.place-monorepo/c85fdc2ff4568018defcb05c08adfc527918144c#wispctl"


def git(*argv):
    return subprocess.run(["git", *argv], capture_output=True, text=True)


def baseline(shared, commit):
    """The latest main-push record whose commit is an ancestor of this one."""
    if git("rev-parse", "--is-shallow-repository").stdout.strip() == "true":
        git("fetch", "--unshallow", "origin")
    repo = Repo()
    runs = sorted(
        (run for run in repo.runs() if is_main_push(run) and run["commit"] != commit),
        key=lambda run: (run["committedAt"], run["createdAt"]),
        reverse=True,
    )
    for run in runs:
        if git("merge-base", "--is-ancestor", run["commit"], commit).returncode == 0:
            path = shared / "baseline.json"
            data = repo.blob(run["result"])
            SCANNER.check(data, label="baseline")
            path.write_bytes(data)
            path.chmod(0o644)
            print(f"baseline: {run['commit']} ({run['site']})", flush=True)
            return path
    print("baseline: none recorded for an ancestor; budgets only", flush=True)
    return None


def measure(root, shared, sandbox):
    """Replay as perf-agent, then live when admitted; copy both results into root."""
    snapshot = subprocess.check_output(
        ["test/snapshot-daemon.sh", str(shared / "daemon")], text=True
    ).strip()
    commit = (
        os.environ.get("TANGLED_SHA")
        or subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
    )
    if not sandbox.can_execute(snapshot):
        raise SystemExit(f"perf-agent cannot execute the daemon snapshot {snapshot}")
    runner_env = {"ALBEDO_TEST_DAEMON": snapshot, "PERF_COMMIT": commit}
    output = sandbox.directory / "results.json"
    base = baseline(shared, commit)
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
            *(["--baseline", str(base)] if base else []),
        ],
        runner_env,
        # Eight scenarios, five runs each; pool runs in real time (about 3 min a run).
        timeout=7200,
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
        # Not under TMPDIR: nix develop makes that a 0700 directory of this uid.
        tempfile.TemporaryDirectory(
            prefix="albedo-perf-snapshot-", dir=SHARED_ROOT
        ) as snapshot,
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
        # run.py writes after every scenario, so a crash leaves a partial
        # result with no gated numbers. It is not a run; publish nothing.
        if not result["gated"]:
            scenarios = ", ".join(result["scenarios"]) or "none"
            raise SystemExit(
                f"replay did not finish (scenarios done: {scenarios}); nothing published"
            )
        # Logs remain useful on fork PRs where no site can be published.
        print(json.dumps(result, indent=2), flush=True)
        live_result = root / "live.json"
        live = read_result(live_result) if live_result.exists() else None
        # Render here too, so a page that cannot be built fails without secrets.
        status = json.loads(live_status.read_text())
        build_run_site(
            root / "site",
            result,
            live,
            status,
            {"did": "", "collection": "", "rkey": "", "pds": None},
        )
        publication = 0
        if os.environ.get("WISP_APP_PASSWORD"):
            publish_args = ["--live-status", str(live_status)]
            if live is not None:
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
