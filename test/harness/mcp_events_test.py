"""The `mcp.events` binding: reserved mint name, host mapping, and defaults.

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
"""

import asyncio
from dataclasses import dataclass, field
from pathlib import Path
import sys
from typing import cast
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "python"))
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from albedo_api import PythonApi  # noqa: E402
import hypothesis_profiles  # noqa: E402
from hypothesis import given, settings, strategies as st  # noqa: E402
from albedo_plugins import mcp as binding  # noqa: E402


class HostError(Exception):
    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code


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


def api(stub: Stub) -> PythonApi:
    return cast(PythonApi, Api(stub))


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


def run(call):
    return asyncio.run(call)


class EventsTest(unittest.TestCase):
    def setUp(self):
        self.stub = Stub()
        self.mcp = binding.Mcp(self.stub, HostError)

    def events(self):
        return self.mcp.events

    def test_list_asks_the_daemon_for_one_server(self):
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

    def test_subscribe_fills_in_the_documented_defaults(self):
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

    def test_subscribe_forwards_arguments_and_max_age(self):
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

    def test_unsubscribe_subscriptions_and_resume_map_to_their_routes(self):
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

    def test_a_host_failure_arrives_as_mcp_error(self):
        self.stub.failing = "mcp_events.list"
        with self.assertRaises(HostError) as refused:
            run(self.events().list("docs"))
        self.assertEqual(refused.exception.code, "unavailable")
        # setup() hands the daemon's error type to the binding as McpError.
        exports = run(binding.setup(api(self.stub)))
        self.assertIs(exports["McpError"], HostError)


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
    def test_a_server_or_tool_named_like_a_binding_is_not_minted(self):
        stub = Stub({"mcp.list": CATALOGUE, "editor_mcp.list": []})
        exports = run(binding.setup(api(stub)))
        mcp = exports["mcp"]
        self.assertIsInstance(mcp.events, binding.Events)
        # `events` and `search` are the binding's own names.
        self.assertNotIsInstance(getattr(mcp, "events"), binding.Server)
        self.assertNotIsInstance(getattr(mcp, "search"), binding.Server)
        # A mintable server keeps its other tools.
        self.assertIsInstance(mcp.docs, binding.Server)
        self.assertEqual(mcp.docs.get.__name__, "get")
        # A tool named like the Server attribute `name` stays un-minted, so
        # the server's own name is still there.
        self.assertEqual(mcp.docs.name, "docs")
        self.assertFalse(callable(mcp.docs.name))
        # Everything stays reachable through the catalogue and call().
        self.assertIn("events/list", [row.name for row in run(mcp.tools())])
        self.assertIs(exports["McpError"], HostError)

    def test_minting_keeps_the_events_binding_usable(self):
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
        self, server, name, arguments, max_age
    ):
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
    def test_no_minted_name_shadows_a_binding_member(self, items):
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
