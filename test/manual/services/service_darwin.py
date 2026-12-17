"""Exercise production launchd commands on a private macOS agent.

Run `nix develop --command python3 test/manual/services/service_darwin.py` after
building cli/bin/albedo. The runner builds one sealed snapshot unless ALBEDO_TEST_DAEMON
is supplied. The agent's HOME, LaunchAgents directory, ALBEDO_HOME and label are
private to the run. Captures and logs stay in the printed evidence directory
(ALBEDO_LAUNCHD_EVIDENCE, or a new temporary one), which the run never removes.
"""

import contextlib
import hashlib
import json
import os
import signal
import subprocess
import sys
import tempfile
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "test"))
sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "e2e"))
import subproc
from harness import ROOT, Albedo, Provider, alive, python, text, wait_until
from wait import poll_until

LAUNCHCTL = "/bin/launchctl"
# Runner-only settings that must never reach the managed daemon.
RUNNER_ONLY = ("ALBEDO_PRELOAD=", "ALBEDO_IDLE_SECONDS=", "ALBEDO_MCP_SECRET=")


def launchctl(*args: str, check: bool = False) -> subprocess.CompletedProcess[str]:
    return subproc.run(
        [LAUNCHCTL, *args], capture_output=True, text=True, timeout=55, check=check
    )


def process_environment(pid: int) -> str:
    return subproc.run(
        ["/bin/ps", "eww", "-o", "command=", "-p", str(pid)],
        capture_output=True,
        text=True,
        check=True,
    ).stdout


def processes_naming(fragment: str) -> list[str]:
    listing = subprocess.run(
        ["/bin/ps", "eww", "-axo", "pid=,command="],
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    return [
        line
        for line in listing.splitlines()
        if fragment in line and str(os.getpid()) != line.split()[0]
    ]


def _run_cli(app: Albedo, evidence: Path, *args: str) -> str:
    result = subproc.run(
        [str(ROOT / "cli/bin/albedo"), *args],
        env=app.env,
        capture_output=True,
        text=True,
        timeout=60,
        check=False,
    )
    with (evidence / "commands.log").open("a") as log:
        log.write(f"{args}: exit {result.returncode}\n{result.stdout}{result.stderr}\n")
    assert result.returncode == 0, result.stdout + result.stderr
    return result.stdout


def _check_identity(app: Albedo, target: str, evidence: Path, name: str) -> int:
    app.daemon.connection = None
    app.daemon.await_ready()
    with app.api("/server") as response:
        server = json.load(response)
    output = launchctl("print", target, check=True).stdout
    (evidence / f"print-{name}.txt").write_text(output)
    assert f"\tpid = {app.connection['pid']}\n" in output
    assert server["pid"] == app.connection["pid"]
    return server["pid"]


def _run_cell(app: Albedo, session: str, cells: list[str], code: str) -> str:
    cells.append(code)
    app.prompt(session, "run it").close()
    app.idle(session)
    return [
        json.loads(part["value"])["value"]
        for entry in app.history(session)["items"]
        if entry["kind"] == "tool" and entry["tool"]["name"] == "python"
        for part in entry["content"]
        if part["kind"] == "json" and part["field"] == "result"
    ][-1]


def _stop_private_artifacts(
    app: Albedo,
    target: str | None,
    kernel_pid: int | None,
    kernel_identity: str | None,
    evidence: Path,
) -> list[str]:
    cleanup_errors: list[str] = []
    try:
        if kernel_pid is not None and alive(kernel_pid):
            # An idle agent needs a daemon to adopt and end its kernels.
            result = subproc.run(
                [str(ROOT / "cli/bin/albedo"), "daemon"],
                env=app.env,
                capture_output=True,
                text=True,
                timeout=60,
                check=False,
            )
            (evidence / "cleanup-start.txt").write_text(
                f"exit {result.returncode}\n{result.stdout}{result.stderr}"
            )
        if target is not None and launchctl("print", target).returncode != 113:
            subproc.run(
                [str(ROOT / "cli/bin/albedo"), "daemon", "--stop", "--kernels"],
                env=app.env,
                capture_output=True,
                timeout=60,
                check=False,
            )
    except (OSError, subprocess.SubprocessError) as error:
        cleanup_errors.append(str(error))
    finally:
        # If adoption failed, signal only the original private kernel.
        try:
            if kernel_pid is not None and alive(kernel_pid):
                if (
                    kernel_identity is None
                    or process_environment(kernel_pid) != kernel_identity
                    or f"ALBEDO_HOME={app.home}" not in kernel_identity
                    or os.getpgid(kernel_pid) != kernel_pid
                ):
                    raise AssertionError("private kernel identity changed")
                os.kill(kernel_pid, signal.SIGTERM)
                wait_until(lambda: not alive(kernel_pid), 30, "private kernel survived")
        except (OSError, subprocess.SubprocessError, AssertionError) as error:
            cleanup_errors.append(str(error))
        try:
            if target is not None and launchctl("print", target).returncode != 113:
                launchctl("bootout", target)
        except (OSError, subprocess.SubprocessError) as error:
            cleanup_errors.append(str(error))
    return cleanup_errors


def _cleanup_production_lifecycle(
    app: Albedo,
    provider: Provider,
    target: str | None,
    kernel_pid: int | None,
    kernel_identity: str | None,
    disabled_before: str,
    evidence: Path,
    uid: int,
) -> None:
    cleanup_errors = _stop_private_artifacts(
        app, target, kernel_pid, kernel_identity, evidence
    )
    cleanup: dict[str, object] = {"errors": cleanup_errors}
    try:
        cleanup = {
            "print": None if target is None else launchctl("print", target).returncode,
            "survivors": processes_naming(f"ALBEDO_HOME={app.home}"),
            "disabled_unchanged": launchctl("print-disabled", f"gui/{uid}").stdout
            == disabled_before,
        }
        poll_until(
            lambda: not processes_naming(f"ALBEDO_HOME={app.home}"),
            30.0,
            interval=0.5,
        )
        cleanup["survivors"] = processes_naming(f"ALBEDO_HOME={app.home}")
        assert cleanup["print"] in (None, 113)
        assert cleanup["survivors"] == []
        assert cleanup["disabled_unchanged"]
    finally:
        try:
            cleanup["errors"] = cleanup_errors
            (evidence / "cleanup.json").write_text(json.dumps(cleanup, indent=2))
            if (app.home / "daemon.log").exists():
                (app.home / "daemon.log").copy(evidence / "daemon.log")
        finally:
            provider.release()
    assert cleanup_errors == []


def test_production_lifecycle() -> None:
    if sys.platform != "darwin":
        pytest.skip("requires a macOS GUI domain")
    evidence = Path(
        os.environ.get("ALBEDO_LAUNCHD_EVIDENCE")
        or tempfile.mkdtemp(prefix="albedo-launchd-native-")
    )
    evidence.mkdir(parents=True, exist_ok=True)
    print(f"native launchd evidence: {evidence}", flush=True)
    uid = os.getuid()
    disabled_before = launchctl("print-disabled", f"gui/{uid}", check=True).stdout
    cells: list[str] = []

    def script(request: dict) -> list:
        if request["input"][-1].get("role") == "user" and cells:
            return python(cells.pop(0))
        return text("done")

    target: str | None = None

    def prepare(app: Albedo) -> None:
        nonlocal target
        label = (
            "systems.albedo.daemon-"
            + hashlib.sha256(str(app.home).encode()).hexdigest()[:16]
        )
        target = f"gui/{uid}/{label}"
        app.env["ALBEDO_LAUNCHCTL"] = LAUNCHCTL
        app.env.pop("ALBEDO_PARENT_PID", None)
        app.daemon.boot_action = lambda daemon: daemon.cli("daemon", "install")

    provider = Provider(script)
    app = Albedo(provider, protocol="responses", prepare=prepare)
    kernel_pid: int | None = None
    kernel_identity: str | None = None
    with contextlib.ExitStack() as stack:
        try:
            stack.enter_context(app)
            assert target is not None
            path = (
                Path(app.env["HOME"])
                / "Library/LaunchAgents"
                / (target.split("/")[-1] + ".plist")
            )
            path.copy(evidence / "generated.plist")
            (evidence / "identity.json").write_text(
                json.dumps({"home": str(app.home), "target": target})
            )
            session = app.session()
            original = _check_identity(app, target, evidence, "installed")
            process = process_environment(original)
            assert "beam" in process.split()[0].lower()
            for key in RUNNER_ONLY:
                assert key not in process
            assert (
                json.loads(_run_cli(app, evidence, "daemon", "status", "--json"))[
                    "class"
                ]
                == "managed"
            )
            kernel_pid = int(
                _run_cell(app, session, cells, "import os\nsurvivor = 41\nos.getpid()")
            )
            kernel_identity = process_environment(kernel_pid)
            _run_cli(app, evidence, "daemon", "--stop")
            assert alive(kernel_pid)
            # Real OS timer is under test: clean exit stays idle beyond throttle.
            restarted = poll_until(
                lambda: (
                    "\tstate = not running\n"
                    not in launchctl("print", target, check=True).stdout
                ),
                11.0,
                interval=0.5,
            )
            assert not restarted, "launchd restarted daemon after clean exit"
            _run_cli(app, evidence, "daemon")
            _check_identity(app, target, evidence, "restarted")
            assert (
                _run_cell(app, session, cells, "(survivor, os.getpid())")
                == f"(41, {kernel_pid})"
            )
            crashed = app.connection["pid"]
            os.kill(crashed, signal.SIGKILL)
            wait_until(lambda: not alive(crashed), 20, "crashed daemon survived")
            assert _check_identity(app, target, evidence, "recovered") != crashed
            assert (
                _run_cell(app, session, cells, "(survivor, os.getpid())")
                == f"(41, {kernel_pid})"
            )
            _run_cli(app, evidence, "daemon", "--stop", "--kernels")
            wait_until(
                lambda: not alive(kernel_pid), 10, "private kernel survived shutdown"
            )
            kernel_pid = None
            _run_cli(app, evidence, "daemon", "uninstall")
            assert not path.exists()
        finally:
            _cleanup_production_lifecycle(
                app,
                provider,
                target,
                kernel_pid,
                kernel_identity,
                disabled_before,
                evidence,
                uid,
            )


if __name__ == "__main__":
    raise SystemExit(pytest.main([__file__]))
