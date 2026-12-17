"""Daemon event frames in a real kernel, with no daemon.

The daemon posts an event once and moves on: nothing answers it, and a handler
reports back by host route. A kernel that dropped the frame, ran it twice, or
let a handler's mistake end a cell would leave a subscription's occurrences
undecided. What a filter does with them belongs to
test/harness/mcp/mcp_events_test.py, and the daemon's posting to the Gleam suites;
this tier shows that the frame reaches the plugin that registered for it.
"""

from types import TracebackType
from typing import Self, cast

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


class Events:
    """A kernel with the run and mcp plugins, and the host calls it made."""

    def __init__(self) -> None:
        self.calls: list[tuple[str, object]] = []
        self.saved: dict[str, object] = {}

        def host(method: str, args: object) -> object:
            self.calls.append((method, args))
            if method == "mcp_events.subscriptions":
                return [{"id": "sub-1", **self.saved}]
            # The boot catalogue: a daemon with no configured servers, and the
            # record every saving route answers with.
            if method in ("mcp.list", "editor_mcp.list"):
                return {"operations": [], "next": None}
            return {}

        self.kernel = Kernel(["run", "mcp"], host=host)

    def __enter__(self) -> Self:
        return self

    def __exit__(
        self,
        _type: type[BaseException] | None,
        _error: BaseException | None,
        _traceback: TracebackType | None,
    ) -> None:
        self.kernel.close()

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


def test_the_batch_reaches_the_filter_the_cell_installed() -> None:
    with Events() as events:
        done = events.kernel.execute(
            "def specs(event):\n"
            "    return event.data.get('folder') == 'specs'\n"
            "await mcp.events.set_filter('sub-1', specs)\n"
            "print('installed')"
        )
        assert done["status"] == "ok", done
        events.post()
        kept = events.host_call("mcp_events.decide")
        assert kept["keep"] == ["e1"]
        assert kept["nonce"] == "n-1"


def test_a_filter_defined_in_a_cell_saves_its_source() -> None:
    with Events() as events:
        done = events.kernel.execute(
            "def specs(event):\n"
            "    return event.data.get('folder') == 'specs'\n"
            "await mcp.events.set_filter('sub-1', specs)\n"
        )
        assert done["status"] == "ok", done
        [saved] = [a for m, a in events.calls if m == "mcp_events.set_filter"]
        assert (
            cast("dict[str, object]", saved)["source"]
            == "def specs(event):\n    return event.data.get('folder') == 'specs'\n"
        )


def test_a_restarted_kernel_reinstalls_the_saved_filter_at_its_next_batch() -> None:
    with Events() as events:
        # The daemon kept the source set_filter sent; the kernel that lost the
        # callable rebuilds it there, against names the session defined.
        events.saved["filter"] = (
            "def specs(event):\n    return event.data.get('folder') == WANTED\n"
        )
        done = events.kernel.execute("WANTED = 'specs'")
        assert done["status"] == "ok", done
        events.post()
        kept = events.host_call("mcp_events.decide")
        assert kept["keep"] == ["e1"]


def test_a_saved_source_that_defines_no_function_is_reported_lost() -> None:
    with Events() as events:
        events.saved["filter"] = "print('not a filter')\n"
        events.post()
        reported = events.host_call("mcp_events.filter_lost")
        assert "no filter" in cast("str", reported["reason"])


def test_a_batch_whose_filter_is_gone_is_reported_lost() -> None:
    with Events() as events:
        # A restarted kernel has no filter: the daemon must be told, so it
        # pauses the subscription instead of polling into nothing.
        events.post()
        reported = events.host_call("mcp_events.filter_lost")
        assert reported["id"] == "sub-1"
        assert "restart" in cast("str", reported["reason"])


def test_a_filter_that_holds_the_loop_is_interrupted_at_its_deadline() -> None:
    with Events() as events:
        # A synchronous filter never reaches an await, so only the kernel's
        # deadline thread can end it; the loop must be free again afterwards.
        done = events.kernel.execute(
            "import sys\n"
            "sys.modules['albedo_plugins.mcp'].FILTER_TIMEOUT_S = 0.5\n"
            "def spin(event):\n"
            "    while True:\n"
            "        pass\n"
            "await mcp.events.set_filter('sub-1', spin)\n"
            "print('installed')"
        )
        assert done["status"] == "ok", done
        events.post()
        reported = events.host_call("mcp_events.filter_lost")
        assert reported["id"] == "sub-1"
        assert "timed out" in cast("str", reported["reason"])
        after = events.kernel.execute("print('loop is free')")
        assert after["status"] == "ok", after
        assert after["output"] == "loop is free\n"


def test_a_filter_deadline_does_not_interrupt_a_running_cell() -> None:
    with Events() as events:
        done = events.kernel.execute(
            "import sys\n"
            "sys.modules['albedo_plugins.mcp'].FILTER_TIMEOUT_S = 0.5\n"
            "async def slow(event):\n"
            "    await asyncio.sleep(30)\n"
            "await mcp.events.set_filter('sub-1', slow)\n"
        )
        assert done["status"] == "ok", done
        events.post()
        # The filter's deadline passes while this cell runs; the cell answers
        # the kernel's host calls meanwhile, the filter_lost report included.
        cell = events.kernel.execute("await asyncio.sleep(1.5)\nprint('cell finished')")
        assert cell["status"] == "ok", cell
        assert cell["output"] == "cell finished\n"
        [reported] = [
            args for method, args in events.calls if method == "mcp_events.filter_lost"
        ]
        assert "timed out" in cast("str", cast("dict[str, object]", reported)["reason"])


def test_a_late_deadline_cancel_does_not_cancel_the_next_await() -> None:
    with Events() as events:
        done = events.kernel.execute(
            "import sys, asyncio\n"
            "B = sys.modules['albedo_plugins.mcp']._STATE.bounded\n"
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
        assert done["status"] == "ok", done
        assert done["output"] == "survived\n"


def test_reinstall_runs_inside_the_filter_deadline() -> None:
    with Events() as events:
        events.saved["filter"] = (
            "def specs(event, value=__import__('time').sleep(30)):\n    return True\n"
        )
        done = events.kernel.execute(
            "import sys\nsys.modules['albedo_plugins.mcp'].FILTER_TIMEOUT_S = 0.3\n"
        )
        assert done["status"] == "ok", done
        events.post()
        reported = events.host_call("mcp_events.filter_lost")
        assert "reinstalling" in cast("str", reported["reason"])


def test_an_event_no_plugin_handles_leaves_the_kernel_running() -> None:
    with Events() as events:
        events.post(name="nobody_listens")
        done = events.kernel.execute("print('still here')")
        assert done["status"] == "ok", done
        assert done["output"] == "still here\n"
