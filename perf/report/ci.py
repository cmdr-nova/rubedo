"""Run the replay gate once as perf-agent, publish it, then exit with its status."""

import contextlib
import json
import os
import subprocess
import sys
import tempfile
from collections.abc import Generator
from datetime import datetime
from pathlib import Path
from typing import Never
from urllib.error import URLError

from isolation import IsolationError, Sandbox
from records import Repo, accepted, is_main_push
from records import baseline as compose
from render import SCANNER, build_site, read_result

from compare import load_budgets, print_summary, required_metrics

SHARED_ROOT = "/dev/shm" if Path("/dev/shm").is_dir() else "/tmp"
WISP = (
    "github:WaveringAna/wisp.place-monorepo/"
    "c85fdc2ff4568018defcb05c08adfc527918144c#wispctl"
)


def git(*argv: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(  # noqa: S603  # fixed git helper
        ["git", *argv],  # noqa: S607  # git from PATH
        capture_output=True,
        text=True,
        check=False,
    )


def commit() -> str:
    return os.environ.get("TANGLED_SHA") or git("rev-parse", "HEAD").stdout.strip()


@contextlib.contextmanager
def measuring() -> Generator[tuple[Path, Path, Sandbox, dict[str, str]]]:
    """Yield (root, shared, sandbox, runner_env) for runs as perf-agent.

    Builds the CLI and a daemon snapshot perf-agent can execute, and stops every
    perf-agent process before returning, so no secret reaches an argv beside it.
    """
    os.environ["ALBEDO_NO_BROWSER"] = "1"
    subprocess.run(
        [  # noqa: S607  # Go toolchain from PATH
            "go",
            "-C",
            "cli",
            "build",
            "-o",
            "bin/",
            "./cmd/albedo...",
        ],
        check=True,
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
            daemon = subprocess.check_output(  # noqa: S603  # local snapshot script
                [  # noqa: S607  # repo-relative script
                    "test/snapshot-daemon.sh",
                    str(shared / "daemon"),
                ],
                text=True,
            ).strip()
            if not sandbox.can_execute(daemon):
                raise SystemExit(
                    f"perf-agent cannot execute the daemon snapshot {daemon}"
                )
            yield (
                root,
                shared,
                sandbox,
                {"ALBEDO_TEST_DAEMON": daemon, "PERF_COMMIT": commit()},
            )
        finally:
            sandbox.close()


def baseline(shared: Path, sha: str) -> Path | None:
    """Each gated metric's baseline among main-push records of ancestors."""
    if git("rev-parse", "--is-shallow-repository").stdout.strip() == "true":
        git("fetch", "--unshallow", "origin")
    repo = Repo()
    runs = sorted(
        (run for run in repo.runs() if is_main_push(run) and run["commit"] != sha),
        # committedAt carries the committer's offset: compare instants.
        key=lambda run: (datetime.fromisoformat(run["committedAt"]), run["createdAt"]),
        reverse=True,
    )
    ancestors = (
        run
        for run in runs
        if git("merge-base", "--is-ancestor", run["commit"], sha).returncode == 0
    )
    composed = compose(ancestors, accepted())
    if composed is None:
        print("baseline: none recorded for an ancestor; budgets only", flush=True)
        return None
    for name, metric in composed["gated"].items():
        print(f"baseline: {name} from {metric['commit']}", flush=True)
    path = shared / "baseline.json"
    data = json.dumps(composed).encode()
    SCANNER.check(data, label="baseline")
    path.write_bytes(data)
    path.chmod(0o644)
    return path


def replay(
    root: Path, shared: Path, sandbox: Sandbox, runner_env: dict[str, str]
) -> int:
    """Replay as perf-agent; copy its result into root and return its exit code."""
    output = sandbox.directory / "results.json"
    pr = os.environ.get("TANGLED_PIPELINE_KIND") == "pull_request"
    try:
        base = None if pr else baseline(shared, runner_env["PERF_COMMIT"])
    except (URLError, TimeoutError) as error:
        print(
            f"historical baseline unavailable ({error}); checking absolute budgets",
            flush=True,
        )
        base = None
    scenarios = load_budgets()["required"] if pr else ()
    try:
        measured = sandbox.run(
            [
                "python3",
                "perf/run.py",
                "--mode",
                "replay",
                "--runs",
                "5",
                "--out",
                str(output),
                *(arg for name in scenarios for arg in ("--scenario", name)),
                *(["--baseline", str(base)] if base else []),
            ],
            runner_env,
            # Spindle stops a workflow at 40 minutes; fail here first, with a reason.
            timeout=1800,
        )
    except subprocess.TimeoutExpired:
        data = sandbox.read(output)
        if data:
            SCANNER.check(data, label="interrupted replay")
            print_summary(json.loads(data))
        raise SystemExit(
            "measurement incomplete: replay exceeded 1800 seconds"
        ) from None
    data = sandbox.read(output)
    if data is None:
        raise SystemExit(measured.returncode or 1)
    SCANNER.check(data, label="replay result")
    (root / "results.json").write_bytes(data)
    return measured.returncode


def main() -> Never:
    # The measurement contract and report tests, every perf/**/*_test.py.
    subprocess.run([sys.executable, "-m", "pytest", "-q", "perf"], check=True)
    with measuring() as (root, shared, sandbox, runner_env):
        measurement = replay(root, shared, sandbox, runner_env)
        result_path = root / "results.json"
        result = read_result(result_path)
        missing = required_metrics(load_budgets()) - result["gated"].keys()
        if missing:
            print(f"missing required metrics: {', '.join(sorted(missing))}", flush=True)
        if result.get("errors") or result.get("pending") or missing:
            print_summary(result)
            raise SystemExit(
                "measurement incomplete; partial metrics excluded from baselines"
            )
        print(f"replay process exit: {measurement}", flush=True)
        print(
            (
                "measurement environment: "
                f"{json.dumps(result.get('runner', {}), sort_keys=True)}"
            ),
            flush=True,
        )
        print_summary(result)
        if result.get("subset"):
            raise SystemExit(measurement or (result["verdict"] != "pass"))
        try:
            # Publication can expose a password in argv. End the model-controlled
            # uid before starting the publisher, even after scenario teardown.
            sandbox.close()
            print("measurement cleanup: complete", flush=True)
            # Build here too, so a site that cannot be built fails without secrets.
            build_site(root / "site")
            print("report build: complete", flush=True)
            if os.environ.get("WISP_APP_PASSWORD"):
                publication = subprocess.run(  # noqa: S603  # fixed publish command
                    [  # noqa: S607  # nix CLI from PATH
                        "nix",
                        "shell",
                        WISP,
                        "-c",
                        "python3",
                        "perf/report/publish.py",
                        "replay",
                        str(result_path),
                    ],
                    check=False,
                ).returncode
                print(f"publication process exit: {publication}", flush=True)
                if publication:
                    print(
                        (
                            "performance report publication failed; see publisher "
                            "output above"
                        ),
                        flush=True,
                    )
            else:
                print("publish skipped: WISP_APP_PASSWORD is unset", flush=True)
        except Exception as error:
            print(f"performance report failed: {error}", flush=True)
            raise
        finally:
            # Preserve fork-PR raw data after every outcome's compact diagnostics.
            print(json.dumps(result, indent=2), flush=True)
        raise SystemExit(measurement or (result["verdict"] != "pass"))


if __name__ == "__main__":
    main()
