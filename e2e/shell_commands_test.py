"""Human shell execution through the person's login shell, and a daemon crash
that interrupts a running command without replaying its effect.

The daemon keeps what only the assembled system shows: the login shell's
environment and crash durability. A command's group ending with the daemon's
SIGTERM is in e2e/kernel_detach_test.py. Receipt delivery, retries, paging,
capture bounds, and capture failure are in-process tests in
apps/albedo/test/albedo/session/shell_delivery_test.gleam.
"""

import json
import os
import shlex
import shutil
import sys
import unittest
from pathlib import Path
from typing import Any

from harness import (
    Albedo,
    Provider,
    exclusive,
    operation_id,
    text,
    wait_until,
)


def python_command(source: str) -> str:
    return shlex.join([sys.executable, "-c", source])


def publish_pid_marker(name: str, value: str) -> str:
    """Build child Python source that publishes a complete PID marker."""
    temporary = name + ".tmp"
    return (
        f"Path({temporary!r}).write_text({value}); "
        f"Path({temporary!r}).replace({name!r}); "
    )


def process_running(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        stat = Path(f"/proc/{pid}/stat")
        return not stat.exists() or stat.read_text().rsplit(")", 1)[1].split()[0] != "Z"
    except ProcessLookupError, FileNotFoundError:
        return False


@exclusive
class ShellCommandTests(unittest.TestCase):
    # Shell startup reads HOME and SHELL: every daemon needs a private environment.
    def setUp(self) -> None:
        self.script = lambda _: text("reported")
        self.provider = Provider(lambda request: self.script(request))
        self.addCleanup(self.provider.close)

        def prepare(app: Albedo) -> None:
            app.daemon.env["HOME"] = str(app.home)
            bash = shutil.which("bash")
            assert bash is not None
            app.daemon.env["SHELL"] = bash
            for key in ("BASH_ENV", "ENV", "ZDOTDIR"):
                app.daemon.env.pop(key, None)
            (app.home / ".bash_profile").write_text(
                "export BANG_LOGIN_PROFILE=loaded\n"
            )

        self.app = Albedo(self.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()

    def url(self, command_id: str) -> str:
        return f"/sessions/{self.session}/shell-commands/{command_id}"

    def put(self, command_id: str, command: str) -> dict[str, Any]:
        with self.app.api(
            self.url(command_id), {"command": command}, method="PUT"
        ) as response:
            return json.load(response)["shell_command"]

    def read(self, command_id: str) -> dict[str, Any]:
        with self.app.api(self.url(command_id)) as response:
            return json.load(response)["shell_command"]

    def done(
        self, command_id: str, *, committed: bool = True, seconds: float = 15
    ) -> dict[str, Any]:
        observed: list[dict[str, Any]] = []

        def ready() -> bool:
            observed[:] = [self.read(command_id)]
            command = observed[0]
            return command["status"] != "running" and (
                not committed or command["history_seq"] is not None
            )

        wait_until(ready, seconds, f"shell command {command_id} did not finish")
        return observed[0]

    def shell_history(self) -> list[dict[str, Any]]:
        return [
            item
            for item in self.app.history(self.session)["items"]
            if item["kind"] == "shell_command"
        ]

    def test_login_shell_cwd_stdin_and_exit_status_without_model_generation(
        self,
    ) -> None:
        command_id = operation_id()
        command = (
            'printf "%s\\n" "$PWD" "$BANG_LOGIN_PROFILE"; '
            + python_command(
                'import os,sys; print("tty",os.isatty(0)); '
                'print("stdin",len(sys.stdin.buffer.read()))'
            )
            + '; printf "stderr-marker\\n" >&2; exit 7'
        )
        self.put(command_id, command)
        result = self.done(command_id)
        self.assertEqual(result["status"], "completed")
        self.assertEqual(result["exit_code"], 7)
        self.assertIn(str(self.app.workspace), result["output"])
        self.assertIn("loaded", result["output"])
        self.assertIn("tty False", result["output"])
        self.assertIn("stdin 0", result["output"])
        self.assertIn("stderr-marker", result["output"])
        self.assertEqual(self.provider.requests, [])
        self.assertEqual(len(self.shell_history()), 1)
        self.assertEqual(self.app.idle(self.session)["status"]["phase"], "idle")

    def test_daemon_crash_interrupts_command_without_replaying_its_effect(self) -> None:
        command_id = operation_id()
        command = python_command(
            "import os,time; from pathlib import Path; "
            'Path("effect").open("a").write("x"); '
            + publish_pid_marker("pid", "str(os.getpid())")
            + "time.sleep(120)"
        )
        self.put(command_id, command)
        marker = self.app.workspace / "pid"
        wait_until(marker.exists, 10, "shell process did not start")
        pid = int(marker.read_text())
        self.app.restart(crash=True)
        self.assertEqual(
            self.done(command_id, committed=False)["status"], "interrupted"
        )
        self.app.idle(self.session)  # reconnect materializes the idle actor
        result = self.done(command_id)
        self.assertEqual(result["status"], "interrupted")
        self.assertEqual(self.put(command_id, command)["status"], "interrupted")
        self.assertEqual((self.app.workspace / "effect").read_text(), "x")
        wait_until(
            lambda: not process_running(pid), 10, "shell process survived daemon crash"
        )
        self.assertEqual(len(self.shell_history()), 1)
        self.assertEqual(self.provider.requests, [])
