"""Verify `end_turn` and `no_reply` host-route fallback for older daemons.

E2E always pairs the kernel with the current daemon, which accepts
`cells.end_turn`; driving the kernel directly tests the fallback to
`cells.no_reply` when an older daemon refuses `cells.end_turn` as unknown,
and confirms real refusals like "no turn is running" do not fall back.
"""

import unittest

from kernel_owner_support import OwnerChannel


class CellEndTurnTest(unittest.TestCase):
    def setUp(self):
        self.channel = OwnerChannel([])
        self.addCleanup(self.channel.close)
        self.assertEqual(self.channel.recv()["type"], "ready")

    def run_and_serve(self, id, code, handler):
        self.channel.send({"type": "execute", "id": id, "code": code})
        calls = []
        while True:
            frame = self.channel.wait_for(
                lambda f: f["type"] == "call" or (f["type"] == "done" and f["id"] == id)
            )
            if frame["type"] == "done":
                return frame, calls
            calls.append(frame["method"])
            self.channel.send(
                {"type": "reply", "id": frame["id"], "value": handler(frame["method"])}
            )

    def test_falls_back_to_cells_no_reply_when_daemon_rejects_end_turn(self):
        def old_daemon(method):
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

    def test_idle_refusal_does_not_retry_legacy_route(self):
        def idle_daemon(method):
            self.assertEqual(method, "cells.end_turn")
            return {"ok": False, "code": "cell", "message": "no turn is running"}

        done, calls = self.run_and_serve("idle", "await end_turn()", idle_daemon)
        self.assertEqual(done["status"], "error", done)
        self.assertIn("no turn is running", done["output"])
        self.assertEqual(calls, ["cells.end_turn"])


if __name__ == "__main__":
    unittest.main()
