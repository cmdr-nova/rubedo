"""Verify quiet-turn guards and host-route fallback without a daemon.

E2E always pairs the kernel with the current daemon, which accepts
`cells.end_turn`; driving the kernel directly tests the fallback to
`cells.no_reply` when an older daemon refuses `cells.end_turn` as unknown,
and confirms real refusals like "no turn is running" do not fall back.
"""

import unittest
from collections.abc import Callable
from typing import Any

from kernel_owner_support import OwnerChannel
from media_capture_support import IMAGE, PNG

REFUSAL = "end_turn cannot run when the cell has stdout/stderr output or attached media"


class CellEndTurnTest(unittest.TestCase):
    def setUp(self) -> None:
        self.channel = OwnerChannel([])
        self.addCleanup(self.channel.close)
        self.assertEqual(self.channel.recv()["type"], "ready")

    def run_and_serve(
        self,
        id: str,
        code: str,
        handler: Callable[[str], dict[str, Any]] | None = None,
    ) -> tuple[dict[str, Any], list[str]]:
        self.channel.send({"type": "execute", "id": id, "code": code})
        calls = []
        while True:
            frame = self.channel.wait_for(
                lambda f: f["type"] == "call" or (f["type"] == "done" and f["id"] == id)
            )
            if frame["type"] == "done":
                return frame, calls
            method = frame["method"]
            calls.append(method)
            reply = {"ok": True, "value": None} if handler is None else handler(method)
            self.channel.send({"type": "reply", "id": frame["id"], "value": reply})

    def test_falls_back_to_cells_no_reply_when_daemon_rejects_end_turn(self) -> None:
        def old_daemon(method: str) -> dict[str, Any]:
            if method == "cells.end_turn":
                return {
                    "ok": False,
                    "code": "cell",
                    "message": "unknown cells operation",
                }
            if method == "cells.no_reply":
                return {"ok": True, "value": None}
            raise AssertionError(f"unexpected call {method!r}")

        for index, code in enumerate(
            (
                "await end_turn('done')",
                "await no_reply('alias')",
            )
        ):
            with self.subTest(code=code):
                done, calls = self.run_and_serve(f"fallback-{index}", code, old_daemon)
                self.assertEqual(done["status"], "ok", done)
                self.assertEqual(calls, ["cells.end_turn", "cells.no_reply"])

    def test_idle_refusal_does_not_retry_legacy_route(self) -> None:
        def idle_daemon(method: str) -> dict[str, Any]:
            self.assertEqual(method, "cells.end_turn")
            return {"ok": False, "code": "cell", "message": "no turn is running"}

        done, calls = self.run_and_serve("idle", "await end_turn()", idle_daemon)
        self.assertEqual(done["status"], "error", done)
        self.assertIn("no turn is running", done["output"])
        self.assertEqual(calls, ["cells.end_turn"])

    def test_silent_cells_can_quiet_the_turn(self) -> None:
        for name in ("end_turn", "no_reply"):
            with self.subTest(name=name):
                result, calls = self.run_and_serve(
                    f"silent-{name}", f"print('', end='')\nawait {name}()"
                )
                self.assertEqual(result["status"], "ok", result)
                self.assertEqual(result["output"], "")
                self.assertEqual(calls, ["cells.end_turn"])

    def test_refusal_returns_output_and_media(self) -> None:
        cases = (
            ("print('printed output')", "printed output\n", []),
            ("import sys; sys.stderr.write('stderr output')", "stderr output", []),
            ("import os; os.write(1, b'fd 1 output')", "fd 1 output", []),
            ("import os; os.write(2, b'fd 2 output')", "fd 2 output", []),
            ("import os; os.write(2, b'\\xe2')", "\ufffd", []),
            (IMAGE, "", [PNG]),
        )
        for name in ("end_turn", "no_reply"):
            for index, (source, output, images) in enumerate(cases):
                with self.subTest(name=name, source=source):
                    result, calls = self.run_and_serve(
                        f"{name}-{index}", f"{source}\nawait {name}()"
                    )
                    self.assertEqual(result["status"], "error", result)
                    self.assertIn(REFUSAL, result["output"])
                    self.assertTrue(result["output"].startswith(output), result)
                    self.assertEqual(result["images"], images)
                    self.assertEqual(calls, [])

    def test_force_quiets_the_turn_with_output_and_media(self) -> None:
        for name in ("end_turn", "no_reply"):
            with self.subTest(name=name):
                done, calls = self.run_and_serve(
                    f"forced-{name}",
                    IMAGE + f"print('kept output')\nawait {name}(force=True)",
                )
                self.assertEqual(done["status"], "ok", done)
                self.assertEqual(done["output"], "kept output\n")
                self.assertEqual(done["images"], [PNG])
                self.assertEqual(calls, ["cells.end_turn"])


if __name__ == "__main__":
    unittest.main()
