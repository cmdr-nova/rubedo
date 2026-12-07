"""The `mcp.events` binding: reserved mint name, host mapping, defaults, filters.

`mcp.events` reads the daemon's `mcp_events` routes and never polls itself:
`list`, `subscribe`, `unsubscribe`, and `subscriptions` each map to one route
with the documented arguments, which the daemon validates. A defect sends the
wrong route or argument, defaults `arguments` to something other than an empty
object, lets the host's failure escape as something other than McpError, or
lets a configured server named `events` (or `search`) shadow the binding when
the boot catalogue is minted. A stub host reaches all of it; the daemon's own
validation of `max_age_ms`, the event contract, and the poll loops belong to
the in-process conformance test
(apps/albedo/test/albedo/composition/mcp_conformance_test.gleam) and the
ledger's model tests
(apps/albedo/test/albedo/composition/mcp_events_ledger_test.gleam).

Filters reach the daemon the same way: `set_filter` and `clear_filter` map to
their routes and install or drop the callable only once the daemon has
answered, and the kernel's `mcp_event_batch` handler runs the installed filter
over a batch and answers `decide` or `filter_lost`. A defect installs a filter
the daemon never saved, decides a batch twice, or notifies the agent about
occurrences a filter rejected.
"""

import asyncio
import subprocess
import sys
import unittest
from collections.abc import Awaitable, Callable
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, cast

PYTHON = Path(__file__).resolve().parents[2] / "python"
sys.path.insert(0, str(PYTHON))
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from hypothesis import given, settings  # noqa: E402
from hypothesis import strategies as st  # noqa: E402

import hypothesis_profiles  # noqa: E402
from albedo_api import HostError, PythonApi  # noqa: E402
from albedo_plugins import mcp as binding  # noqa: E402
from albedo_plugins import mcp_filters  # noqa: E402


@dataclass
class Stub:
    """The daemon's routes, answering `answers` and keeping every call."""

    answers: dict[str, object] = field(default_factory=dict)
    failing: str | None = None
    calls: list[tuple[str, dict[str, object]]] = field(default_factory=list)

    async def __call__(self, route: str, args: dict[str, object]) -> object:
        self.calls.append((route, args))
        if route == self.failing:
            raise HostError("unavailable", f"{route} is unavailable")
        return self.answers.get(route, {})


@dataclass
class Api:
    """What `setup(api)` reads."""

    host: Stub
    HostError: type[Exception] = HostError
    on_event: Callable[[str, Callable[[dict[str, object]], Awaitable[None]]], None] | (
        None
    ) = None
    owns_resources: Callable[[Callable[[], bool]], None] | None = None


def api(stub: Stub) -> PythonApi:
    return cast("PythonApi", Api(stub))


SUBSCRIPTION = {
    "id": "sub-1",
    "server": "docs",
    "name": "documents/changed",
    "delivery": "poll",
    "arguments": {"folder": "specs"},
    "cursor": "c-1",
    "max_age_ms": 5000,
    "next_at": 1700000000000,
    "status": "active",
    "detail": None,
    "truncated": False,
}


def run(call: Any) -> Any:
    return asyncio.run(call)


class EventsTest(unittest.TestCase):
    def setUp(self) -> None:
        self.stub = Stub()
        self.mcp = binding.Mcp(self.stub, HostError)

    def events(self) -> binding.Events:
        return self.mcp.events

    def test_list_asks_the_daemon_for_one_server(self) -> None:
        found = [
            {
                "name": "documents/changed",
                "description": "a document changed",
                "delivery": ["poll"],
                "inputSchema": {"type": "object", "properties": {"folder": {}}},
                "payloadSchema": {"type": "object"},
            }
        ]
        self.stub.answers["mcp_events.list"] = found
        listed = run(self.events().list("docs"))
        self.assertEqual(self.stub.calls, [("mcp_events.list", {"server": "docs"})])
        self.assertEqual([event.name for event in listed], ["documents/changed"])
        # Nested objects are records too, so a cell reads `event.inputSchema.type`.
        self.assertEqual(listed[0].inputSchema.type, "object")

    def test_subscribe_fills_in_the_documented_defaults(self) -> None:
        self.stub.answers["mcp_events.subscribe"] = SUBSCRIPTION
        subscription = run(self.events().subscribe("docs", "documents/changed"))
        self.assertEqual(
            self.stub.calls,
            [
                (
                    "mcp_events.subscribe",
                    {
                        "server": "docs",
                        "name": "documents/changed",
                        "arguments": {},
                        "max_age_ms": None,
                    },
                )
            ],
        )
        self.assertEqual(subscription.id, "sub-1")
        self.assertEqual(subscription.arguments.folder, "specs")
        self.assertFalse(subscription.truncated)

    def test_subscribe_forwards_arguments_and_max_age(self) -> None:
        self.stub.answers["mcp_events.subscribe"] = SUBSCRIPTION
        run(
            self.events().subscribe(
                "docs",
                "documents/changed",
                {"folder": "specs", "limit": 5},
                max_age_ms=5000,
            )
        )
        _, args = self.stub.calls[0]
        self.assertEqual(args["arguments"], {"folder": "specs", "limit": 5})
        self.assertEqual(args["max_age_ms"], 5000)
        # The daemon owns the range rule: an out-of-range age is forwarded.
        run(self.events().subscribe("docs", "documents/changed", max_age_ms=10**12))
        self.assertEqual(self.stub.calls[1][1]["max_age_ms"], 10**12)

    def test_unsubscribe_subscriptions_and_resume_map_to_their_routes(self) -> None:
        # The signature promises a bool, not whatever the host answered.
        self.stub.answers["mcp_events.unsubscribe"] = 1
        self.stub.answers["mcp_events.subscriptions"] = [SUBSCRIPTION]
        self.stub.answers["mcp_events.resume"] = SUBSCRIPTION
        self.assertIs(run(self.events().unsubscribe("sub-1")), True)
        listed = run(self.events().subscriptions())
        resumed = run(self.events().resume("sub-1"))
        self.assertEqual(
            self.stub.calls,
            [
                ("mcp_events.unsubscribe", {"id": "sub-1"}),
                ("mcp_events.subscriptions", {}),
                ("mcp_events.resume", {"id": "sub-1"}),
            ],
        )
        self.assertEqual(resumed.status, "active")
        self.assertEqual([sub.status for sub in listed], ["active"])

    def test_a_host_failure_arrives_as_mcp_error(self) -> None:
        self.stub.failing = "mcp_events.list"
        with self.assertRaises(HostError) as refused:
            run(self.events().list("docs"))
        self.assertEqual(refused.exception.code, "unavailable")
        # setup() hands the daemon's error type to the binding as McpError.
        exports = run(binding.setup(api(self.stub)))
        self.assertIs(exports["McpError"], binding.McpError)


def only_specs(event: object) -> bool:
    """A synchronous filter: notify only about the specs folder."""
    data = getattr(event, "data", None)
    return isinstance(data, dict) and data.get("folder") == "specs"


async def only_documents(event: object) -> bool:
    """An asynchronous filter, as one that awaits a tool would be."""
    await asyncio.sleep(0)
    return getattr(event, "name", None) == "documents/changed"


OCCURRENCES: list[dict[str, object]] = [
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


def batch(
    nonce: str = "n-1", events: list[dict[str, object]] | None = None
) -> dict[str, object]:
    """One `mcp_event_batch` event frame, as the daemon posts it."""
    return {
        "type": "event",
        "id": "frame-1",
        "name": "mcp_event_batch",
        "payload": {
            "id": "sub-1",
            "nonce": nonce,
            "server": "docs",
            "name": "documents/changed",
            "cursor": "c-2",
            "nextPollMs": 5000,
            "hasMore": False,
            "truncated": False,
            "events": OCCURRENCES if events is None else events,
        },
    }


class FilterTest(unittest.TestCase):
    """The routes that install and drop a subscription's filter."""

    def setUp(self) -> None:
        binding._FILTERS.clear()
        self.stub = Stub()

    def tearDown(self) -> None:
        binding._FILTERS.clear()
        binding._HOST = None

    def events(self) -> binding.Events:
        return binding.Events(self.stub)

    def test_set_filter_saves_the_source_and_then_installs_it(self) -> None:
        self.stub.answers["mcp_events.set_filter"] = SUBSCRIPTION

        record = run(self.events().set_filter("sub-1", only_specs))
        [(route, args)] = self.stub.calls
        self.assertEqual(route, "mcp_events.set_filter")
        self.assertEqual(args["id"], "sub-1")
        # The source is dedented, so a filter written inside a cell or a test
        # reinstalls from the text the daemon saved.
        self.assertTrue(cast("str", args["source"]).startswith("def only_specs("), args)
        self.assertIn("return isinstance(data", cast("str", args["source"]))
        self.assertIs(binding._FILTERS["sub-1"], only_specs)
        self.assertEqual(record.id, "sub-1")

    def test_a_nested_or_bound_filter_saves_no_source(self) -> None:
        def nested(event: object) -> bool:
            return True

        self.assertIsNone(mcp_filters.source(nested))
        self.assertIsNone(mcp_filters.source(lambda event: True))
        self.assertIsNone(mcp_filters.source(only_specs.__call__))

    def test_a_filter_python_cannot_quote_saves_no_source(self) -> None:
        # A builtin has no source: the daemon still filters, and the record it
        # shows has nothing to reinstall from.
        run(self.events().set_filter("sub-1", cast("Any", len)))
        self.assertIsNone(self.stub.calls[0][1]["source"])
        self.assertIs(binding._FILTERS["sub-1"], len)

    def test_a_refused_filter_installs_nothing(self) -> None:
        self.stub.failing = "mcp_events.set_filter"
        with self.assertRaises(HostError):
            run(self.events().set_filter("sub-1", only_specs))
        self.assertEqual(binding._FILTERS, {})

    def test_a_filter_that_is_not_callable_is_refused_before_the_daemon(self) -> None:
        not_callable: Any = "specs"
        with self.assertRaises(TypeError):
            run(self.events().set_filter("sub-1", not_callable))
        self.assertEqual(self.stub.calls, [])
        self.assertEqual(binding._FILTERS, {})

    def test_clear_filter_drops_it_once_the_daemon_answers(self) -> None:
        self.stub.answers["mcp_events.clear_filter"] = SUBSCRIPTION
        binding._FILTERS["sub-1"] = only_specs
        record = run(self.events().clear_filter("sub-1"))
        self.assertEqual(
            self.stub.calls, [("mcp_events.clear_filter", {"id": "sub-1"})]
        )
        self.assertNotIn("sub-1", binding._FILTERS)
        self.assertEqual(record.status, "active")

    def test_a_refused_clear_keeps_the_filter_installed(self) -> None:
        binding._FILTERS["sub-1"] = only_specs
        self.stub.failing = "mcp_events.clear_filter"
        with self.assertRaises(HostError):
            run(self.events().clear_filter("sub-1"))
        self.assertIs(binding._FILTERS["sub-1"], only_specs)

    def test_unsubscribe_drops_the_filter_after_the_daemon_answers(self) -> None:
        binding._FILTERS["sub-1"] = only_specs
        self.stub.answers["mcp_events.unsubscribe"] = True
        self.assertTrue(run(self.events().unsubscribe("sub-1")))
        self.assertNotIn("sub-1", binding._FILTERS)

    def test_setup_registers_the_batch_handler_that_setup_gave_a_host(self) -> None:
        registered: dict[str, Callable[[dict[str, object]], Awaitable[None]]] = {}
        self.stub.answers["mcp.list"] = []
        self.stub.answers["editor_mcp.list"] = []
        api = Api(
            self.stub,
            on_event=lambda name, handler: registered.update({name: handler}),
        )
        run(binding.setup(cast("PythonApi", api)))
        self.assertIs(registered["mcp_event_batch"], binding._handle_batch)
        # The handler runs the filter against the host setup() was given.
        binding._FILTERS["sub-1"] = only_specs
        run(registered["mcp_event_batch"](batch()))
        self.assertEqual(self.stub.calls[-1][0], "mcp_events.decide")

    def test_the_plugin_loads_no_filter_code_until_a_filter_is_used(self) -> None:
        # Every kernel loads the plugin, and few filter: the filter code is
        # memory each of them would otherwise keep.
        probe = (
            "import sys; sys.path.insert(0, sys.argv[1]); import albedo_plugins.mcp; "
            "print('albedo_plugins.mcp_filters' in sys.modules)"
        )
        result = subprocess.run(
            [sys.executable, "-c", probe, str(PYTHON)],
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(result.stdout.strip(), "False", result.stderr)

    def test_an_installed_filter_keeps_the_kernel_from_idling_out(self) -> None:
        # A filter lives only in this kernel, so the kernel must not be
        # released as idle while one is installed.
        owners: list[Callable[[], bool]] = []
        self.stub.answers["mcp.list"] = []
        self.stub.answers["editor_mcp.list"] = []
        api = Api(self.stub, owns_resources=owners.append)
        run(binding.setup(cast("PythonApi", api)))
        [owns] = owners
        binding._FILTERS.clear()
        self.assertFalse(owns())
        binding._FILTERS["sub-1"] = only_specs
        try:
            self.assertTrue(owns())
        finally:
            binding._FILTERS.clear()


class BatchTest(unittest.TestCase):
    """The kernel's side of one `mcp_event_batch`: decide, or report it lost."""

    def setUp(self) -> None:
        binding._FILTERS.clear()
        binding._INFLIGHT.clear()
        self.stub = Stub()
        binding._HOST = self.stub

    def tearDown(self) -> None:
        binding._FILTERS.clear()
        binding._INFLIGHT.clear()
        binding._HOST = None

    def decided(self) -> dict[str, object]:
        [(route, args)] = self.stub.calls
        self.assertEqual(route, "mcp_events.decide")
        return args

    def test_a_synchronous_filter_keeps_only_what_it_accepts(self) -> None:
        binding._FILTERS["sub-1"] = only_specs
        run(binding._handle_batch(batch()))
        self.assertEqual(
            self.decided(),
            {"id": "sub-1", "nonce": "n-1", "keep": ["e1"]},
        )

    def test_an_async_filter_is_awaited(self) -> None:
        binding._FILTERS["sub-1"] = only_documents
        run(binding._handle_batch(batch()))
        self.assertEqual(self.decided()["keep"], ["e1", "e2"])

    def test_a_batch_without_its_filter_is_reported_lost(self) -> None:
        # What a kernel restart leaves: the daemon keeps polling a subscription
        # whose filter is gone, so it has to pause it and tell the agent.
        run(binding._handle_batch(batch()))
        [(route, args)] = self.stub.calls
        self.assertEqual(route, "mcp_events.filter_lost")
        self.assertEqual(args["id"], "sub-1")
        self.assertIn("restart", cast("str", args["reason"]))
        self.assertEqual(binding._INFLIGHT, set())

    def test_a_failing_filter_is_reported_lost(self) -> None:
        def broken(event: object) -> bool:
            raise ValueError("no route matches /specs")

        binding._FILTERS["sub-1"] = broken
        run(binding._handle_batch(batch()))
        [(route, args)] = self.stub.calls
        self.assertEqual(route, "mcp_events.filter_lost")
        self.assertEqual(args["reason"], "filter failed: no route matches /specs")
        self.assertNotIn("sub-1", binding._FILTERS)
        # The batch is no longer in flight, so a later poll can decide.
        self.assertEqual(binding._INFLIGHT, set())

    def test_a_non_boolean_filter_result_is_reported_lost(self) -> None:
        binding._FILTERS["sub-1"] = lambda event: 1
        run(binding._handle_batch(batch()))
        [(route, args)] = self.stub.calls
        self.assertEqual(route, "mcp_events.filter_lost")
        self.assertIn("int", cast("str", args["reason"]))
        self.assertNotIn("sub-1", binding._FILTERS)

    def test_a_filter_slower_than_the_deadline_is_reported_lost(self) -> None:
        async def stuck(event: object) -> bool:
            await asyncio.sleep(3600)
            return True

        binding._FILTERS["sub-1"] = stuck
        original = binding.FILTER_TIMEOUT_S
        binding.FILTER_TIMEOUT_S = 0.01
        try:
            run(binding._handle_batch(batch()))
        finally:
            binding.FILTER_TIMEOUT_S = original
        [(route, args)] = self.stub.calls
        self.assertEqual(route, "mcp_events.filter_lost")
        self.assertEqual(args["reason"], "filter failed: TimeoutError")
        self.assertEqual(binding._INFLIGHT, set())

    def test_a_resent_batch_is_decided_once(self) -> None:
        # The daemon resends a batch it has not been answered for. Running the
        # filter twice would notify the agent twice about one occurrence.
        started, release = asyncio.Event(), asyncio.Event()
        runs: list[object] = []

        async def slow(event: object) -> bool:
            runs.append(getattr(event, "eventId", ""))
            started.set()
            await release.wait()
            return True

        binding._FILTERS["sub-1"] = slow

        async def scenario() -> None:
            first = asyncio.get_running_loop().create_task(
                binding._handle_batch(batch())
            )
            await started.wait()
            release.set()
            await binding._handle_batch(batch())  # the resend, still in flight
            await first

        run(scenario())
        self.assertEqual(runs, ["e1", "e2"])
        self.assertEqual([route for route, _ in self.stub.calls], ["mcp_events.decide"])


CATALOGUE = [
    {
        "name": "events/list",
        "server": "events",
        "kind": "tool",
        "tool": "list_documents",
        "description": "list documents",
        "parameters": {"type": "object", "properties": {}},
    },
    {
        "name": "events/search",
        "server": "events",
        "kind": "tool",
        "tool": "search",
        "description": "search documents",
        "parameters": {"type": "object", "properties": {}},
    },
    {
        "name": "search/find",
        "server": "search",
        "kind": "tool",
        "tool": "find",
        "description": "find in the catalogue",
        "parameters": {"type": "object", "properties": {}},
    },
    {
        "name": "docs/get",
        "server": "docs",
        "kind": "tool",
        "tool": "get",
        "description": "read a document",
        "parameters": {"type": "object", "properties": {"id": {}}},
    },
    {
        "name": "docs/name",
        "server": "docs",
        "kind": "tool",
        "tool": "name",
        "description": "a tool whose identifier is the Server's own",
        "parameters": {},
    },
]


class MintingTest(unittest.TestCase):
    def test_a_server_or_tool_named_like_a_binding_is_not_minted(self) -> None:
        stub = Stub({"mcp.list": CATALOGUE, "editor_mcp.list": []})
        exports = run(binding.setup(api(stub)))
        mcp = exports["mcp"]
        self.assertIsInstance(mcp.events, binding.Events)
        # `events` and `search` are the binding's own names.
        self.assertNotIsInstance(mcp.events, binding.Server)
        self.assertNotIsInstance(mcp.search, binding.Server)
        # A mintable server keeps its other tools.
        self.assertIsInstance(mcp.docs, binding.Server)
        self.assertEqual(mcp.docs.get.__name__, "get")
        # A tool named like the Server attribute `name` stays un-minted, so
        # the server's own name is still there.
        self.assertEqual(mcp.docs.name, "docs")
        self.assertFalse(callable(mcp.docs.name))
        # Everything stays reachable through the catalogue and call().
        self.assertIn("events/list", [row.name for row in run(mcp.tools())])
        self.assertIs(exports["McpError"], binding.McpError)

    def test_minting_keeps_the_events_binding_usable(self) -> None:
        stub = Stub({"mcp.list": CATALOGUE, "editor_mcp.list": []})
        stub.answers["mcp_events.subscriptions"] = []
        mcp = run(binding.setup(api(stub)))["mcp"]
        self.assertEqual(run(mcp.events.subscriptions()), [])


WORD = st.text(alphabet="abcXYZ_-/ ", min_size=1, max_size=12)
VALUE = st.recursive(
    st.none() | st.booleans() | st.integers() | st.text(max_size=8),
    lambda inner: (
        st.lists(inner, max_size=3) | st.dictionaries(WORD, inner, max_size=3)
    ),
    max_leaves=5,
)


class SubscriptionPropertyTest(unittest.TestCase):
    @settings(max_examples=hypothesis_profiles.cases(100))
    @given(
        WORD.filter(str.strip),
        WORD.filter(str.strip),
        st.dictionaries(WORD, VALUE, max_size=4),
        st.none() | st.integers(),
    )
    def test_subscribe_forwards_exactly_what_it_was_given(
        self,
        server: str,
        name: str,
        arguments: dict[str, Any],
        max_age: int | None,
    ) -> None:
        stub = Stub({"mcp_events.subscribe": {"id": "sub-1"}})
        events = binding.Events(stub)
        run(events.subscribe(server, name, arguments, max_age_ms=max_age))
        self.assertEqual(
            stub.calls,
            [
                (
                    "mcp_events.subscribe",
                    {
                        "server": server,
                        "name": name,
                        "arguments": arguments,
                        "max_age_ms": max_age,
                    },
                )
            ],
        )

    @settings(max_examples=hypothesis_profiles.cases(100))
    @given(
        st.lists(
            st.fixed_dictionaries(
                {"name": WORD, "server": WORD, "kind": st.just("tool"), "tool": WORD}
            ),
            max_size=8,
        )
    )
    def test_no_minted_name_shadows_a_binding_member(
        self, items: list[dict[str, Any]]
    ) -> None:
        catalogue = [
            {**item, "description": "", "parameters": {"type": "object"}}
            for item in items
        ]
        stub = Stub({"mcp.list": catalogue, "editor_mcp.list": []})
        reserved = set(dir(binding.Mcp)) | set(vars(binding.Mcp))
        exports = run(binding.setup(api(stub)))
        mcp = exports["mcp"]
        self.assertIsInstance(mcp.events, binding.Events)
        minted = set(vars(mcp)) - {"_host", "events"}
        self.assertEqual(minted & reserved, set())


if __name__ == "__main__":
    unittest.main()
