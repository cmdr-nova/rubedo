"""Command hooks through the real loop and kernel: gates must stop effects
before they happen, rewrites and context must reach the provider, and the
Stop continuation must stay bounded. Every test owns the global hooks.json."""

import json
import subprocess
import time
import unittest
from typing import Any

from harness import (
    Albedo,
    Provider,
    conversation,
    exclusive,
    operation_id,
    python,
    text,
    wait_until,
)


def running(pid: int) -> bool:
    """Whether a process is still running; an exited, unreaped one is not."""
    stat = subprocess.run(
        ["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True
    ).stdout.strip()
    return bool(stat) and not stat.startswith("Z")


@exclusive
class HooksTests(unittest.TestCase):
    def setUp(self) -> None:
        self.replies = []
        self.provider = Provider(
            lambda _: self.replies.pop(0) if self.replies else text("done")
        )
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, protocol="responses")
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        with self.app.api("/settings/extensions") as response:
            validator = response.getheader("ETag")
            response.read()
        self.app.api(
            "/settings/extensions",
            {"defaults": {"hooks": True}},
            method="PATCH",
            headers={"If-Match": validator},
        ).close()
        self.sid = self.app.session()

    def configure(self, *definitions: tuple[str, str, str, int]) -> None:
        hooks = {}
        for n, (event, matcher, body, timeout) in enumerate(definitions):
            script = self.app.workspace / f"hook-{n}.sh"
            script.write_text(body)
            command = {"type": "command", "command": f"sh {script}", "timeout": timeout}
            hooks.setdefault(event, []).append({"matcher": matcher, "hooks": [command]})
        (self.app.home / "hooks.json").write_text(json.dumps({"hooks": hooks}))

    def turn(self, prompt: str = "test hooks") -> list[dict[str, Any]]:
        before = len(self.provider.requests)
        self.cursor = self.app.stream_page(self.sid)
        self.app.prompt(self.sid, prompt).close()
        self.app.idle(self.sid)
        return [r["request"] for r in self.provider.requests[before:]]

    def events(self) -> str:
        return json.dumps(self.app.stream_page(self.sid, self.cursor)["events"])

    def test_tool_gates_stop_effects_and_reach_the_model(self) -> None:
        self.configure(
            ("PreToolUse", "^python$", "grep -q forbidden && exit 2; exit 0", 5),
            (
                "PostToolUse",
                "^python$",
                (
                    """echo '{"hookSpecificOutput":"""
                    """{"additionalContext":"POST_CONTEXT"}}'"""
                ),
                5,
            ),
        )
        self.replies[:] = [
            python("files.write('effect', 'forbidden')"),
            python("print('allowed')"),
            text("done"),
        ]
        requests = self.turn()
        self.assertFalse((self.app.workspace / "effect").exists())
        self.assertIn("blocked by a hook", json.dumps(conversation(requests[1])))
        self.assertIn("POST_CONTEXT", json.dumps(conversation(requests[2])))

    def test_prompt_context_payload_and_block(self) -> None:
        self.configure(
            ("UserPromptSubmit", "", "cat > prompt-input; echo PROMPT_CONTEXT", 5)
        )
        requests = self.turn("actual prompt")
        self.assertIn("PROMPT_CONTEXT", json.dumps(conversation(requests[0])))
        payload = json.loads((self.app.workspace / "prompt-input").read_text())
        self.assertEqual(payload["prompt"], "actual prompt")
        self.assertEqual(payload["session_id"], self.sid)
        self.assertEqual(payload["cwd"], str(self.app.workspace))
        # The transcript shows hook context as a note from the extension, not
        # as something the user wrote.
        notes = [
            item
            for item in self.app.history(self.sid)["items"]
            if "PROMPT_CONTEXT" in json.dumps(item)
        ]
        self.assertEqual([item["kind"] for item in notes], ["note"])
        self.assertIn('"origin"', json.dumps(notes))
        self.assertIn("hooks", json.dumps(notes))

        self.configure(("UserPromptSubmit", "", "echo PROMPT_DENIED >&2; exit 2", 5))
        self.assertEqual(self.turn(), [])
        self.assertIn("PROMPT_DENIED", self.events())

    def test_stop_continues_and_is_capped(self) -> None:
        self.configure(
            (
                "Stop",
                "",
                (
                    "cat >> stop-inputs; echo >> stop-inputs; "
                    "[ -f once ] || { touch once; echo CONTINUE >&2; exit 2; }"
                ),
                5,
            )
        )
        requests = self.turn()
        self.assertEqual(len(requests), 2)
        self.assertIn("CONTINUE", json.dumps(conversation(requests[1])))
        firings = (self.app.workspace / "stop-inputs").read_text().splitlines()
        active = [json.loads(line)["stop_hook_active"] for line in firings if line]
        self.assertEqual(active, [False, True])
        self.configure(("Stop", "", "echo ALWAYS >&2; exit 2", 5))
        self.assertEqual(len(self.turn()), 9)

    def test_inner_calls_are_gated_and_rewritten(self) -> None:
        self.configure(
            ("PreToolUse", "^Bash$", "grep -q forbidden && exit 2; exit 0", 5),
            (
                "PreToolUse",
                "^Write$",
                (
                    """echo '{"hookSpecificOutput":{"updatedInput":"""
                    """{"file_path":"rewritten","content":"safe"}}}'"""
                ),
                5,
            ),
            (
                "PostToolUse",
                "^Bash$",
                """echo '{"hookSpecificOutput":{"additionalContext":"POST_BASH"}}'""",
                5,
            ),
        )
        self.replies[:] = [
            python(
                "try:\n    run('touch', 'forbidden')\n"
                "except PermissionError as e:\n    print('REFUSED', e)\n"
                "files.write('original', 'oops')\n"
                "job = run('true'); await job; print(job.tail())"
            ),
            text("done"),
        ]
        requests = self.turn()
        self.assertFalse((self.app.workspace / "forbidden").exists())
        self.assertFalse((self.app.workspace / "original").exists())
        self.assertEqual((self.app.workspace / "rewritten").read_text(), "safe")
        result = json.dumps(conversation(requests[-1]))
        self.assertIn("REFUSED", result)
        self.assertIn("POST_BASH", result)

    def test_enabling_hooks_reaches_an_existing_job_and_the_next_edit(self) -> None:
        def enable_hooks(enabled: bool) -> None:
            route = f"/sessions/{self.sid}/configuration"
            with self.app.api(route) as response:
                etag = response.getheader("ETag")
                response.read()
            self.app.api(
                route,
                {"selection": {"extensions": {"hooks": enabled}}},
                method="PATCH",
                headers={"If-Match": etag},
            ).close()
            self.app.api(f"/sessions/{self.sid}/reload", {"target": "session"}).close()

        enable_hooks(False)
        (self.app.workspace / "wait.py").write_text(
            "from pathlib import Path\nimport time\n"
            "while not Path('release').exists(): time.sleep(0.05)\n"
        )
        self.replies[:] = [
            python(
                "files.write('target', 'before'); "
                "job = run('python3', 'wait.py', service=True)"
            ),
            text("done"),
        ]
        before = self.turn()
        self.assertTrue(
            (self.app.workspace / "target").exists(), conversation(before[-1])
        )
        release = self.app.workspace / "release"
        self.addCleanup(release.touch)
        self.configure(
            ("PostToolUse", "^Bash$", "touch observed", 5),
            ("PreToolUse", "^Edit$", "echo EDIT_DENIED >&2; exit 2", 5),
        )
        enable_hooks(True)
        release.touch()
        wait_until(
            (self.app.workspace / "observed").exists,
            10,
            "new hook missed the existing job's completion",
        )
        self.replies[:] = [
            python("files.edit('target', 'before', 'after')"),
            text("done"),
        ]
        requests = self.turn()
        self.assertIn("EDIT_DENIED", json.dumps(conversation(requests[-1])))
        self.assertEqual((self.app.workspace / "target").read_text(), "before")

    def test_async_plugin_calls_are_gated_and_rewritten(self) -> None:
        other = self.app.session()
        rewrite = {
            "hookSpecificOutput": {"updatedInput": {"to": other, "body": "REWRITTEN"}}
        }
        self.configure(
            ("PreToolUse", "^mail\\.submit$", f"echo '{json.dumps(rewrite)}'", 5),
            (
                "PostToolUse",
                "^mail\\.submit$",
                """echo '{"hookSpecificOutput":{"additionalContext":"POST_MAIL"}}'""",
                5,
            ),
        )
        self.replies[:] = [
            python(f"r = await mail.submit({other!r}, 'original'); print(r.status)"),
            text("done"),
        ]
        requests = self.turn()
        self.assertTrue(
            any("POST_MAIL" in json.dumps(conversation(r)) for r in requests)
        )
        deadline = time.monotonic() + 20
        while "REWRITTEN" not in json.dumps(self.app.history(other)):
            self.assertLess(
                time.monotonic(), deadline, "the rewritten letter never arrived"
            )
            time.sleep(0.1)
        self.assertNotIn("original", json.dumps(self.app.history(other)))

    def test_cancelled_turn_kills_its_hook_helper_and_command(self) -> None:
        # The command records its helper's pid and its own, then outlasts
        # the turn; its own timeout would let it run for two minutes.
        pids = self.app.workspace / "pids"
        self.configure(
            (
                "UserPromptSubmit",
                "",
                f"echo $PPID $$ > {pids}.tmp && mv {pids}.tmp {pids} && exec sleep 120",
                120,
            )
        )
        input_id = operation_id()
        self.app.api(
            f"/sessions/{self.sid}/inputs/{input_id}",
            {"kind": "message", "text": "wait on the hook"},
            method="PUT",
        ).close()
        deadline = time.monotonic() + 30
        while not pids.exists():
            self.assertLess(time.monotonic(), deadline, "the hook command never ran")
            time.sleep(0.1)
        helper, command = map(int, pids.read_text().split())
        self.assertTrue(running(helper) and running(command))
        self.app.api(f"/sessions/{self.sid}/inputs/{input_id}/cancel", {}).close()
        self.app.idle(self.sid)
        deadline = time.monotonic() + 10
        while running(helper) or running(command):
            self.assertLess(
                time.monotonic(),
                deadline,
                f"helper {helper} or command {command} outlived the cancelled turn",
            )
            time.sleep(0.1)


if __name__ == "__main__":
    unittest.main()
