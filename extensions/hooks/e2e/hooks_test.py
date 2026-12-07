"""Command hooks from hooks.json through the assembled daemon.

The defect class: the hooks extension's helper process never asked, the
event it is given mapped wrongly (tool names, payload fields), or a verdict
lost on the way back across the kernel for calls made inside a cell. The
helper is a Python process the daemon starts per hook event and the gated
calls run in the real kernel, so only the assembled system shows them. The
loop's handling of verdicts is tested in
apps/albedo/test/albedo/model_loop/hook_verdicts_test.gleam, the command
runner in test/harness/hook_command_test.py, and verdict merging in
packages/albedo_sdk/test/albedo_sdk/hook_test.gleam. The test owns the
global hooks.json."""

import json
import unittest
from typing import Any

from harness import (
    Albedo,
    Provider,
    conversation,
    exclusive,
    python,
    text,
)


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
        self.app.prompt(self.sid, prompt).close()
        self.app.idle(self.sid)
        return [r["request"] for r in self.provider.requests[before:]]

    def test_inner_calls_are_gated_and_rewritten(self) -> None:
        self.configure(
            ("UserPromptSubmit", "", "cat > prompt-input", 5),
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
        requests = self.turn("actual prompt")
        payload = json.loads((self.app.workspace / "prompt-input").read_text())
        self.assertEqual(payload["hook_event_name"], "UserPromptSubmit")
        self.assertEqual(payload["prompt"], "actual prompt")
        self.assertEqual(payload["session_id"], self.sid)
        self.assertEqual(payload["cwd"], str(self.app.workspace))
        self.assertFalse((self.app.workspace / "forbidden").exists())
        self.assertFalse((self.app.workspace / "original").exists())
        self.assertEqual((self.app.workspace / "rewritten").read_text(), "safe")
        result = json.dumps(conversation(requests[-1]))
        self.assertIn("REFUSED", result)
        self.assertIn("POST_BASH", result)


if __name__ == "__main__":
    unittest.main()
