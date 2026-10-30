"""Human shell execution stays durable, bounded, and separate from model turns."""

from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shlex
import shutil
import sqlite3
import sys
import threading
import unittest
import urllib.error

from harness import Albedo, Provider, exclusive, operation_id, python, text, wait_until


def python_command(source):
    return shlex.join([sys.executable, "-c", source])


def process_running(pid):
    try:
        os.kill(pid, 0)
        stat = Path(f"/proc/{pid}/stat")
        return not stat.exists() or stat.read_text().rsplit(")", 1)[1].split()[0] != "Z"
    except (ProcessLookupError, FileNotFoundError):
        return False


@exclusive
class ShellCommandTests(unittest.TestCase):
    # Shell startup reads HOME and SHELL: every daemon needs a private environment.
    def setUp(self):
        self.script = lambda _: text("reported")
        self.provider = Provider(lambda request: self.script(request))
        self.addCleanup(self.provider.close)

        def prepare(app):
            app.daemon.env["HOME"] = str(app.home)
            app.daemon.env["SHELL"] = shutil.which("bash")
            for key in ("BASH_ENV", "ENV", "ZDOTDIR"):
                app.daemon.env.pop(key, None)
            (app.home / ".bash_profile").write_text(
                "export BANG_LOGIN_PROFILE=loaded\n"
            )

        self.app = Albedo(self.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()

    def url(self, command_id):
        return f"/sessions/{self.session}/shell-commands/{command_id}"

    def put(self, command_id, command):
        with self.app.api(
            self.url(command_id), {"command": command}, method="PUT"
        ) as response:
            return json.load(response)["shell_command"]

    def read(self, command_id):
        with self.app.api(self.url(command_id)) as response:
            return json.load(response)["shell_command"]

    def done(self, command_id, *, committed=True):
        observed = []

        def ready():
            observed[:] = [self.read(command_id)]
            command = observed[0]
            return command["status"] != "running" and (
                not committed or command["history_seq"] is not None
            )

        wait_until(ready, 15, f"shell command {command_id} did not finish")
        return observed[0]

    def shell_history(self):
        return [
            item
            for item in self.app.history(self.session)["items"]
            if item["kind"] == "shell_command"
        ]

    def output_page(self, command_id, offset=0, limit=65536):
        with self.app.api(
            self.url(command_id) + f"/output?offset={offset}&limit={limit}"
        ) as response:
            return json.load(response)

    def test_login_shell_cwd_stdin_and_exit_status_without_model_generation(self):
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

    def test_result_is_in_next_model_request_without_fabricated_tool_calls(self):
        command_id = operation_id()
        command = "printf 'user-shell-foobar\\n'"
        self.put(command_id, command)
        result = self.done(command_id)
        history = self.shell_history()
        self.assertEqual(len(history), 1)
        self.assertEqual(history[0]["position"], result["history_seq"])
        metadata = next(
            part["value"]
            for part in history[0]["content"]
            if part["kind"] == "json" and part["field"] == "shell_command"
        )
        self.assertEqual(metadata["id"], command_id)
        self.assertEqual(metadata["command"], command)
        self.assertEqual(self.provider.requests, [])
        self.app.prompt(self.session, "What did the user command print?").close()
        self.app.idle(self.session)
        sent = json.dumps(self.provider.requests[-1]["request"]["input"])
        self.assertIn("user-shell-foobar", sent)
        self.assertIn("printf", sent)
        self.assertNotIn("function_call_output", sent)

    def test_model_reads_output_beyond_its_context_excerpt_through_read_only_binding(
        self,
    ):
        command_id = operation_id()
        self.put(
            command_id,
            python_command(
                'import sys; sys.stdout.write("h"*65536+"read-through-daemon")'
            ),
        )
        self.done(command_id)

        def script(request):
            if any(
                item.get("type") == "function_call_output" for item in request["input"]
            ):
                return text("read")
            return python(
                f"page = await output.read_shell({command_id!r}, offset=65536); "
                "assert page.next_offset is None; print(page.text)"
            )

        self.script = script
        self.app.prompt(self.session, "Read the rest of that command output.").close()
        self.app.idle(self.session)
        sent = json.dumps(self.provider.requests[-1]["request"]["input"])
        self.assertIn("read-through-daemon", sent)
        self.assertEqual(len(self.provider.requests), 2)

    def test_same_identity_retries_execute_once_and_changed_intent_conflicts(self):
        command_id = operation_id()
        command = python_command(
            'from pathlib import Path; p=Path("effect"); p.open("a").write("x")'
        )
        with ThreadPoolExecutor(max_workers=6) as executor:
            results = list(
                executor.map(lambda _: self.put(command_id, command), range(6))
            )
        self.done(command_id)
        self.assertTrue(all(item["id"] == command_id for item in results))
        self.assertEqual((self.app.workspace / "effect").read_text(), "x")
        with self.assertRaises(urllib.error.HTTPError) as failure:
            self.put(command_id, command + "; printf changed")
        self.assertEqual(failure.exception.code, 409)
        self.assertEqual(len(self.shell_history()), 1)

    def test_completion_during_model_turn_is_visible_but_commits_after_it(self):
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)

        def script(_request):
            entered.set()
            if not release.wait(15):
                raise AssertionError("fixture never released model turn")
            return text("current-agent-turn")

        self.script = script
        self.app.prompt(self.session, "Hold this response.").close()
        self.assertTrue(entered.wait(5))
        try:
            command_id = operation_id()
            self.put(command_id, "printf 'parallel-shell-result\\n'")
            result = self.done(command_id, committed=False)
            self.assertIsNone(result["history_seq"])
            self.assertEqual(self.shell_history(), [])
            with self.app.api(f"/sessions/{self.session}?tail=0") as response:
                snapshot = json.load(response)
            self.assertIn(
                command_id, [item["id"] for item in snapshot["shell_commands"]]
            )
            reset = self.app.stream_page(self.session, tail=0)
            self.assertIn(command_id, json.dumps(reset))
            self.assertEqual(len(self.provider.requests), 1)
        finally:
            release.set()
        self.app.idle(self.session)
        result = self.done(command_id)
        items = self.app.history(self.session)["items"]
        assistant = next(item for item in items if item["kind"] == "assistant")
        self.assertLess(assistant["position"], result["history_seq"])
        self.assertEqual(len(self.provider.requests), 1)

    def test_second_running_command_is_refused_and_stop_reaps_descendants(self):
        command_id = operation_id()
        source = (
            "import os,subprocess,sys,time; from pathlib import Path; "
            'child=subprocess.Popen([sys.executable,"-c","import time;time.sleep(120)"]); '
            'Path("pids").write_text(f"{os.getpid()} {child.pid}"); '
            'print("started",flush=True); time.sleep(120)'
        )
        self.put(command_id, python_command(source))
        marker = self.app.workspace / "pids"
        wait_until(marker.exists, 10, "shell process did not start")
        pids = list(map(int, marker.read_text().split()))
        with self.assertRaises(urllib.error.HTTPError) as failure:
            self.put(operation_id(), "printf should-not-run")
        self.assertEqual(failure.exception.code, 409)
        with self.app.api(self.url(command_id) + "/stop", {}) as response:
            json.load(response)
        result = self.done(command_id)
        self.assertEqual(result["status"], "cancelled")
        wait_until(
            lambda: not any(map(process_running, pids)),
            10,
            "shell descendants survived stop",
        )
        self.assertEqual(self.provider.requests, [])

    def test_utf8_output_pages_are_complete_and_terminal_controls_are_inert(self):
        command_id = operation_id()
        visible = "α🌙z" * 12
        source = f'import sys; sys.stdout.write({visible!r}); sys.stdout.flush(); sys.stdout.buffer.write(b"\\x1b]52;c;Zm9v\\x07")'
        self.put(command_id, python_command(source))
        result = self.done(command_id)
        pieces, offset = [], 0
        while True:
            page = self.output_page(command_id, offset, 7)
            pieces.append(page["text"])
            if page["next_offset"] is None:
                break
            self.assertGreater(page["next_offset"], offset)
            offset = page["next_offset"]
        full = "".join(pieces)
        self.assertIn(visible, full)
        self.assertNotIn("\x1b", full)
        self.assertNotIn("\x07", full)
        self.assertEqual(result["output_bytes"], len(full.encode()))
        self.assertFalse(result["truncated"])

    def test_large_capture_is_bounded_but_retained_end_is_reachable(self):
        command_id = operation_id()
        command = python_command('import sys; sys.stdout.write("x"*(17*1024*1024))')
        self.put(command_id, command)
        result = self.done(command_id)
        self.assertTrue(result["truncated"])
        self.assertEqual(result["output_bytes"], 16 * 1024 * 1024)
        self.assertLessEqual(len(result["output"].encode()), 65536)
        tail = self.output_page(command_id, result["output_bytes"] - 32)
        self.assertEqual(tail, {"text": "x" * 32, "next_offset": None})
        self.app.prompt(self.session, "Inspect the command output.").close()
        self.app.idle(self.session)
        sent = json.dumps(self.provider.requests[-1]["request"]["input"])
        self.assertNotIn("x" * 20000, sent)

    def test_fork_preserves_capture_and_rewind_keeps_retry_receipt_without_reexecution(
        self,
    ):
        self.app.prompt(self.session, "before shell").close()
        self.app.idle(self.session)
        first = next(
            item
            for item in self.app.history(self.session)["items"]
            if item["kind"] == "user"
        )
        command_id = operation_id()
        command = "printf x >> fork-effect; printf forked-shell-output"
        self.put(command_id, command)
        self.done(command_id)
        self.app.prompt(self.session, "after shell").close()
        self.app.idle(self.session)
        last = next(
            item
            for item in reversed(self.app.history(self.session)["items"])
            if item["kind"] == "user"
        )
        branch = operation_id()
        with self.app.api(
            f"/sessions/{branch}",
            {
                "kind": "fork",
                "source_session_id": self.session,
                "checkpoint_id": last["checkpoint_id"],
            },
            method="PUT",
            headers={"If-None-Match": "*"},
        ) as response:
            json.load(response)
        copied = [
            item
            for item in self.app.history(branch)["items"]
            if item["kind"] == "shell_command"
        ]
        self.assertEqual(len(copied), 1)
        with self.app.api(
            f"/sessions/{branch}/shell-commands/{command_id}/output"
        ) as response:
            self.assertEqual(json.load(response)["text"], "forked-shell-output")
        self.app.prompt(branch, "What did the shell print?").close()
        self.app.idle(branch)
        self.assertIn(
            "forked-shell-output",
            json.dumps(self.provider.requests[-1]["request"]["input"]),
        )
        with self.app.api(
            f"/sessions/{self.session}/rewind",
            {
                "checkpoint_id": first["checkpoint_id"],
            },
        ) as response:
            json.load(response)
        self.assertEqual(self.shell_history(), [])
        recovered = self.put(command_id, command)
        self.assertEqual(recovered["status"], "completed")
        self.assertIsNone(recovered["history_seq"])
        self.assertEqual(self.shell_history(), [])
        self.assertEqual((self.app.workspace / "fork-effect").read_text(), "x")
        self.assertEqual(len(self.provider.requests), 3)

    def test_plain_message_or_assistant_bang_text_is_not_executable(self):
        self.script = lambda _: text("!touch assistant-must-not-run")
        self.app.prompt(self.session, "!touch user-message-must-not-run").close()
        self.app.idle(self.session)
        self.assertFalse((self.app.workspace / "assistant-must-not-run").exists())
        self.assertFalse((self.app.workspace / "user-message-must-not-run").exists())
        self.assertEqual(self.shell_history(), [])
        self.assertEqual(len(self.provider.requests), 1)

    def test_capture_storage_failure_stops_effects_and_records_failed_outcome(self):
        def fail_capture(_app):
            with sqlite3.connect(self.app.home / "albedo.sqlite") as db:
                db.execute(
                    "CREATE TRIGGER bang_shell_capture_failure BEFORE INSERT ON shell_command_output "
                    "BEGIN SELECT RAISE(ABORT, 'simulated capture failure'); END"
                )

        self.app.restart(prepare=fail_capture)
        command_id = operation_id()
        self.put(
            command_id,
            python_command(
                "import os,time; from pathlib import Path; "
                'Path("pid").write_text(str(os.getpid())); print("capture",flush=True); '
                "time.sleep(120)"
            ),
        )
        marker = self.app.workspace / "pid"
        wait_until(marker.exists, 10, "shell process did not start")
        pid = int(marker.read_text())
        result = self.done(command_id)
        self.assertEqual(result["status"], "failed")
        self.assertTrue(result["error"])
        wait_until(
            lambda: not process_running(pid),
            10,
            "command survived capture persistence failure",
        )
        self.assertEqual(self.provider.requests, [])

    def test_session_deletion_reaps_command_and_removes_output(self):
        command_id = operation_id()
        self.put(
            command_id,
            python_command(
                "import os,time; from pathlib import Path; "
                'Path("pid").write_text(str(os.getpid())); print("retained",flush=True); '
                "time.sleep(120)"
            ),
        )
        marker = self.app.workspace / "pid"
        wait_until(marker.exists, 10, "shell process did not start")
        pid = int(marker.read_text())
        resource = f"/sessions/{self.session}?view=configuration"
        with self.app.api(resource) as response:
            validator = response.getheader("ETag")
            response.read()
        with self.app.api(
            resource, method="DELETE", headers={"If-Match": validator}
        ) as response:
            self.assertEqual(json.load(response)["state"], "complete")
        wait_until(
            lambda: not process_running(pid),
            10,
            "shell process survived session deletion",
        )
        with self.assertRaises(urllib.error.HTTPError) as failure:
            self.read(command_id)
        self.assertEqual(failure.exception.code, 404)

    def test_graceful_restart_stops_command_without_rerunning_it(self):
        command_id = operation_id()
        command = python_command(
            "import os,time; from pathlib import Path; "
            'Path("effect").open("a").write("x"); '
            'Path("pid").write_text(str(os.getpid())); time.sleep(120)'
        )
        self.put(command_id, command)
        marker = self.app.workspace / "pid"
        wait_until(marker.exists, 10, "shell process did not start")
        pid = int(marker.read_text())
        self.app.restart()
        recovered = self.done(command_id, committed=False)
        self.assertIn(recovered["status"], ("cancelled", "interrupted"))
        self.app.idle(self.session)  # reconnect materializes the idle actor
        result = self.done(command_id)
        self.assertIn(result["status"], ("cancelled", "interrupted"))
        self.assertEqual(self.put(command_id, command)["status"], result["status"])
        self.assertEqual((self.app.workspace / "effect").read_text(), "x")
        wait_until(
            lambda: not process_running(pid),
            10,
            "shell process survived daemon shutdown",
        )
        self.assertEqual(self.provider.requests, [])

    def test_daemon_crash_interrupts_command_without_replaying_its_effect(self):
        command_id = operation_id()
        command = python_command(
            "import os,time; from pathlib import Path; "
            'Path("effect").open("a").write("x"); '
            'Path("pid").write_text(str(os.getpid())); time.sleep(120)'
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
