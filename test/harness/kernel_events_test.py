"""Daemon event frames in a real kernel, with no daemon.

The daemon posts an event once and moves on: nothing answers it, and a handler
reports back by host route. A kernel that dropped the frame, ran it twice, or
let a handler's mistake end a cell would leave a subscription's occurrences
undecided. What a filter does with them belongs to
test/harness/mcp_events_test.py, and the daemon's posting to the Gleam suites;
this tier shows that the frame reaches the plugin that registered for it.
"""

import unittest
from typing import cast

from kernel_owner_support import Kernel

OCCURRENCES = [
    {
        "eventId": "e1",
        "name": "documents/changed",
        "timestamp": "2026-01-01T00:00:00Z",
        "data": {"folder": "specs"},
    },
    {
        "eventId": "e2",
        "name": "documents/changed",
        "timestamp": "2026-01-01T00:00:01Z",
        "data": {"folder": "drafts"},
    },
]


class KernelEventsTest(unittest.TestCase):
    def setUp(self) -> None:
        self.calls: list[tuple[str, object]] = []

        self.saved: dict[str, object] = {}

        def host(method: str, args: object) -> object:
            self.calls.append((method, args))
            if method == "mcp_events.subscriptions":
                return [{"id": "sub-1", **self.saved}]
            # The boot catalogue: a daemon with no configured servers, and the
            # record every saving route answers with.
            return [] if method in ("mcp.list", "editor_mcp.list") else {}

        self.kernel = Kernel(["run", "mcp"], host=host)
        self.addCleanup(self.kernel.close)

    def post(self, name: str = "mcp_event_batch", **payload: object) -> None:
        self.kernel.send(
            {
                "type": "event",
                "id": "frame-1",
                "name": name,
                "payload": {
                    "id": "sub-1",
                    "nonce": "n-1",
                    "server": "docs",
                    "nextPollMs": 5000,
                    "hasMore": False,
                    "truncated": False,
                    "events": OCCURRENCES,
                    **payload,
                },
            }
        )

    def host_call(self, method: str) -> dict[str, object]:
        """The next `method` call, answering every other host call meanwhile, as
        a daemon does (a reinstall reads the saved subscriptions first)."""
        while True:
            frame = self.kernel.wait_for(lambda f: f["type"] == "call", timeout=15)
            self.kernel.answer(frame)
            if frame["method"] == method:
                return cast("dict[str, object]", frame["args"])

    def test_the_batch_reaches_the_filter_the_cell_installed(self) -> None:
        done = self.kernel.execute(
            "def specs(event):\n"
            "    return event.data.get('folder') == 'specs'\n"
            "await mcp.events.set_filter('sub-1', specs)\n"
            "print('installed')"
        )
        self.assertEqual(done["status"], "ok", done)
        self.post()
        kept = self.host_call("mcp_events.decide")
        self.assertEqual(kept["keep"], ["e1"])
        self.assertEqual(kept["nonce"], "n-1")

    def test_a_filter_defined_in_a_cell_saves_its_source(self) -> None:
        done = self.kernel.execute(
            "def specs(event):\n"
            "    return event.data.get('folder') == 'specs'\n"
            "await mcp.events.set_filter('sub-1', specs)\n"
        )
        self.assertEqual(done["status"], "ok", done)
        [saved] = [a for m, a in self.calls if m == "mcp_events.set_filter"]
        self.assertEqual(
            cast("dict[str, object]", saved)["source"],
            "def specs(event):\n    return event.data.get('folder') == 'specs'\n",
        )

    def test_a_restarted_kernel_reinstalls_the_saved_filter_at_its_next_batch(
        self,
    ) -> None:
        # The daemon kept the source set_filter sent; the kernel that lost the
        # callable rebuilds it there, against names the session defined.
        self.saved["filter"] = (
            "def specs(event):\n    return event.data.get('folder') == WANTED\n"
        )
        done = self.kernel.execute("WANTED = 'specs'")
        self.assertEqual(done["status"], "ok", done)
        self.post()
        kept = self.host_call("mcp_events.decide")
        self.assertEqual(kept["keep"], ["e1"])

    def test_a_saved_source_that_defines_no_function_is_reported_lost(self) -> None:
        self.saved["filter"] = "print('not a filter')\n"
        self.post()
        reported = self.host_call("mcp_events.filter_lost")
        self.assertIn("no filter", cast("str", reported["reason"]))

    def test_a_batch_whose_filter_is_gone_is_reported_lost(self) -> None:
        # A restarted kernel has no filter: the daemon must be told, so it
        # pauses the subscription instead of polling into nothing.
        self.post()
        reported = self.host_call("mcp_events.filter_lost")
        self.assertEqual(reported["id"], "sub-1")
        self.assertIn("restart", cast("str", reported["reason"]))

    def test_a_filter_that_holds_the_loop_is_interrupted_at_its_deadline(self) -> None:
        # A synchronous filter never reaches an await, so only the kernel's
        # deadline thread can end it; the loop must be free again afterwards.
        done = self.kernel.execute(
            "import sys\n"
            "sys.modules['albedo_plugins.mcp'].FILTER_TIMEOUT_S = 0.5\n"
            "def spin(event):\n"
            "    while True:\n"
            "        pass\n"
            "await mcp.events.set_filter('sub-1', spin)\n"
            "print('installed')"
        )
        self.assertEqual(done["status"], "ok", done)
        self.post()
        reported = self.host_call("mcp_events.filter_lost")
        self.assertEqual(reported["id"], "sub-1")
        self.assertIn("timed out", cast("str", reported["reason"]))
        after = self.kernel.execute("print('loop is free')")
        self.assertEqual(after["status"], "ok", after)
        self.assertEqual(after["output"], "loop is free\n")

    def test_a_filter_deadline_does_not_interrupt_a_running_cell(self) -> None:
        done = self.kernel.execute(
            "import sys\n"
            "sys.modules['albedo_plugins.mcp'].FILTER_TIMEOUT_S = 0.5\n"
            "async def slow(event):\n"
            "    await asyncio.sleep(30)\n"
            "await mcp.events.set_filter('sub-1', slow)\n"
        )
        self.assertEqual(done["status"], "ok", done)
        self.post()
        # The filter's deadline passes while this cell runs; the cell answers
        # the kernel's host calls meanwhile, the filter_lost report included.
        cell = self.kernel.execute("await asyncio.sleep(1.5)\nprint('cell finished')")
        self.assertEqual(cell["status"], "ok", cell)
        self.assertEqual(cell["output"], "cell finished\n")
        [reported] = [
            args for method, args in self.calls if method == "mcp_events.filter_lost"
        ]
        self.assertIn(
            "timed out", cast("str", cast("dict[str, object]", reported)["reason"])
        )

    def test_a_late_deadline_cancel_does_not_cancel_the_next_await(self) -> None:
        done = self.kernel.execute(
            "import sys, asyncio\n"
            "B = sys.modules['albedo_plugins.mcp']._BOUNDED\n"
            "async def probe():\n"
            "    async def call():\n"
            "        while True:\n"
            "            pass\n"
            "    try:\n"
            "        await B(call, 0.2)\n"
            "    except TimeoutError:\n"
            "        pass\n"
            "    await asyncio.sleep(0.2)\n"
            "    return 'survived'\n"
            "t = asyncio.ensure_future(probe())\n"
            "await asyncio.sleep(0.8)\n"
            "print('cancelled' if t.cancelled() else t.result())\n"
        )
        self.assertEqual(done["status"], "ok", done)
        self.assertEqual(done["output"], "survived\n")

    def test_reinstall_runs_inside_the_filter_deadline(self) -> None:
        self.saved["filter"] = (
            "def specs(event, value=__import__('time').sleep(30)):\n    return True\n"
        )
        done = self.kernel.execute(
            "import sys\nsys.modules['albedo_plugins.mcp'].FILTER_TIMEOUT_S = 0.3\n"
        )
        self.assertEqual(done["status"], "ok", done)
        self.post()
        reported = self.host_call("mcp_events.filter_lost")
        self.assertIn("reinstalling", cast("str", reported["reason"]))

    def test_an_event_no_plugin_handles_leaves_the_kernel_running(self) -> None:
        self.post(name="nobody_listens")
        done = self.kernel.execute("print('still here')")
        self.assertEqual(done["status"], "ok", done)
        self.assertEqual(done["output"], "still here\n")


if __name__ == "__main__":
    unittest.main()
