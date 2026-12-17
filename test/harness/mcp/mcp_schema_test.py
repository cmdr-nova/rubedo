"""How `mcp.call` checks a tool's structuredContent against its outputSchema
(albedo_plugins/mcp_schema.py and
python/runtime/services/albedo_schema_check.py).

server/tools#output-schema: "Clients SHOULD validate structured results
against this schema". basic#json-schema-usage: a schema without `$schema` is
2020-12, an unsupported dialect is reported as such, a `$ref` to a network
URI is never dereferenced, and validation is bounded against hostile
schemas. A defect reports a mismatch as valid or a match as invalid, reports
an unsupported dialect, a broken schema or a refused `$ref` as invalid rather
than not checked, fetches a remote `$ref`, lets a backtracking pattern hold
the check, checks a result past the size, depth or object bounds, takes a
scalar from a 2025-11-25 server as valid, hands a cancelled check's late
answer to the next one, or leaves a helper running after a cancelled check or
a kernel shutdown. The helper is a real process, so this is the cheapest tier
that sees its bounds.
"""

import asyncio
import contextlib
import os
import resource
import sys
import threading
from collections.abc import Generator
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from typing import cast, override
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "python"))
import albedo_schema_check
from albedo_plugins import mcp_schema
from kernel_owner_support import Kernel

STRINGS = {"type": "array", "items": {"type": "string"}}
HOSTILE = {"type": "string", "pattern": "^(a+)+$"}


class Checker:
    """An event loop with a helper process of its own."""

    def __init__(self, runner: asyncio.Runner) -> None:
        self.runner = runner

    def checked(
        self, result: dict[str, object], schema: object, *, legacy: bool = False
    ) -> dict[str, object]:
        return self.runner.run(mcp_schema.checked(result, schema, legacy=legacy))

    def verdict(
        self, result: dict[str, object], schema: object, *, legacy: bool = False
    ) -> tuple[object, object]:
        checked = self.checked(result, schema, legacy=legacy)
        return checked["structuredContentValid"], checked["structuredContentError"]


@contextlib.contextmanager
def checker() -> Generator[Checker]:
    with asyncio.Runner() as runner:
        mcp_schema._HELPER = mcp_schema.Helper()
        try:
            yield Checker(runner)
        finally:
            runner.run(mcp_schema._HELPER.close())


class Requests(BaseHTTPRequestHandler):
    """Records every request, as a fetched `$ref` would make one."""

    def do_GET(self) -> None:
        cast("Recording", self.server).seen.append(self.path)
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b'{"type": "string"}')

    @override
    def log_message(self, format: str, *args: object) -> None:
        pass


class Recording(HTTPServer):
    """A loopback server that keeps every path it was asked for."""

    def __init__(self) -> None:
        super().__init__(("127.0.0.1", 0), Requests)
        self.seen: list[str] = []

    @property
    def base(self) -> str:
        return f"http://127.0.0.1:{self.server_address[1]}"


@contextlib.contextmanager
def recording() -> Generator[Recording]:
    server = Recording()
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        yield server
    finally:
        server.shutdown()
        server.server_close()


def test_a_result_is_checked_against_its_output_schema() -> None:
    with checker() as check:
        assert check.verdict({"structuredContent": ["a"]}, STRINGS) == (True, None)
        valid, error = check.verdict({"structuredContent": ["a", 2]}, STRINGS)
        assert valid is False
        assert "/1" in str(error)
        # Any JSON value may be structured content at 2026-07-28.
        assert check.verdict({"structuredContent": "x"}, {"type": "string"}) == (
            True,
            None,
        )


def test_the_result_keeps_what_the_server_sent() -> None:
    result: dict[str, object] = {
        "content": [],
        "structuredContent": [1],
        "extra": {"a": 1},
    }
    with checker() as check:
        checked = check.checked(result, STRINGS)
    assert {key: checked[key] for key in result} == result


def test_a_tool_without_a_schema_or_reporting_an_error_is_not_checked() -> None:
    # An error result that carries structuredContent is not checked either,
    # and keeps it as sent.
    failed: dict[str, object] = {"isError": True, "structuredContent": [1]}
    with checker() as check:
        assert check.verdict({"structuredContent": 1}, None) == (None, None)
        valid, error = check.verdict({"isError": True, "content": []}, STRINGS)
        checked = check.checked(failed, STRINGS, legacy=True)
    assert valid is None
    assert "reported an error" in str(error)
    assert checked["structuredContentValid"] is None
    assert "reported an error" in str(checked["structuredContentError"])
    assert checked["structuredContent"] is failed["structuredContent"]


def test_a_legacy_server_must_return_an_object() -> None:
    # 2026-07-28 allows any JSON value; 2025-11-25 and earlier an object.
    with checker() as check:
        for schema in (None, {"type": "string"}):
            valid, error = check.verdict(
                {"structuredContent": "x"}, schema, legacy=True
            )
            assert valid is False
            assert "JSON object" in str(error)
        assert check.verdict(
            {"structuredContent": {"a": 1}}, {"type": "object"}, legacy=True
        ) == (True, None)
        assert check.verdict({"content": []}, None, legacy=True) == (None, None)


def test_a_missing_structured_result_breaks_the_schema() -> None:
    with checker() as check:
        valid, error = check.verdict({"content": []}, STRINGS)
    assert valid is False
    assert "no structuredContent" in str(error)


def test_dialects_default_to_2020_12_and_others_are_named() -> None:
    # prefixItems is 2020-12; draft-07 ignores it.
    tuple_schema = {"prefixItems": [{"type": "string"}]}
    draft7 = {"$schema": "http://json-schema.org/draft-07/schema#", **tuple_schema}
    unknown = {"$schema": "https://example.com/my-dialect", "type": "string"}
    with checker() as check:
        assert check.verdict({"structuredContent": [1]}, tuple_schema)[0] is False
        assert check.verdict({"structuredContent": [1]}, draft7)[0] is True
        valid, error = check.verdict({"structuredContent": 1}, unknown)
    assert valid is None
    assert "not supported" in str(error)


def test_a_broken_schema_is_not_checked() -> None:
    with checker() as check:
        valid, error = check.verdict({"structuredContent": 1}, {"type": 5})
    assert valid is None
    assert "not a valid schema" in str(error)


def test_finite_inherited_hard_limits_are_not_raised() -> None:
    hard = {
        resource.RLIMIT_CORE: 0,
        resource.RLIMIT_CPU: 2,
        resource.RLIMIT_AS: 4096,
    }
    calls: list[tuple[int, tuple[int, int]]] = []

    def getrlimit(kind: int) -> tuple[int, int]:
        return 0, hard[kind]

    def setrlimit(kind: int, limits: tuple[int, int]) -> None:
        calls.append((kind, limits))
        if limits[1] > hard[kind] or limits[0] > limits[1]:
            raise ValueError("not allowed to raise maximum limit")

    with (
        mock.patch.object(albedo_schema_check.resource, "getrlimit", getrlimit),
        mock.patch.object(albedo_schema_check.resource, "setrlimit", setrlimit),
        mock.patch.object(
            albedo_schema_check.resource,
            "getrusage",
            return_value=type("Usage", (), {"ru_utime": 0.1, "ru_stime": 0.1})(),
        ),
        mock.patch.object(albedo_schema_check.signal, "setitimer"),
        mock.patch.object(albedo_schema_check.sys, "platform", "linux"),
        mock.patch.object(albedo_schema_check, "check", return_value=(True, None)),
    ):
        albedo_schema_check.limit()
        assert albedo_schema_check.bounded({}, {}) == (True, None)
    assert (resource.RLIMIT_AS, (4096, 4096)) in calls
    assert (resource.RLIMIT_CPU, (2, 2)) in calls


def test_a_bad_pattern_does_not_escape_the_schema_checker() -> None:
    schema = {"type": "string", "pattern": "["}
    # Constructing a validator does not check its regular expressions; the
    # real validator raises when iter_errors evaluates this pattern. `check`,
    # not `bounded`: `bounded` sets the CPU limit of the process it runs in,
    # here the test worker, which Linux then kills a few seconds later.
    validator = albedo_schema_check.Draft202012Validator(schema)
    limits = resource.getrlimit(resource.RLIMIT_CPU)
    with mock.patch.object(albedo_schema_check, "checker", return_value=validator):
        valid, error = albedo_schema_check.check(schema, "x")
    assert valid is None
    assert "unterminated character set" in str(error)
    assert resource.getrlimit(resource.RLIMIT_CPU) == limits


def test_an_eof_from_the_schema_checker_has_a_clear_error() -> None:
    class Pipe:
        def write(self, _: bytes) -> None:
            pass

        async def drain(self) -> None:
            pass

        async def readline(self) -> bytes:
            return b""

    class Process:
        stdin = Pipe()
        stdout = Pipe()

    async def ask() -> tuple[bool | None, str | None]:
        helper = mcp_schema.Helper()
        helper.started = mock.AsyncMock(return_value=Process())
        return await helper.check({}, "{}")

    valid, error = asyncio.run(ask())
    assert valid is None
    assert error == "the result could not be checked: the schema checker exited"


def test_close_waits_for_every_discarded_helper() -> None:
    async def run() -> tuple[bool, bool, bool]:
        class Process:
            returncode = None

            def __init__(self) -> None:
                self.done = asyncio.Event()
                self.waited = False

            def kill(self) -> None:
                pass

            async def wait(self) -> int:
                await self.done.wait()
                self.waited = True
                return 0

        helper = mcp_schema.Helper()
        first, second = Process(), Process()
        helper.process = cast("asyncio.subprocess.Process", first)
        helper.discard()
        helper.process = cast("asyncio.subprocess.Process", second)
        helper.discard()
        closing = asyncio.create_task(helper.close())
        second.done.set()
        await asyncio.sleep(0)
        first_finished_before_release = first.waited
        first.done.set()
        await closing
        return first_finished_before_release, first.waited, second.waited

    before, first, second = asyncio.run(run())
    assert not before
    assert first and second


def test_no_network_document_is_ever_fetched() -> None:
    # Implementations MUST NOT automatically dereference $ref values that
    # resolve to a network URI (basic#json-schema-usage). Each way a schema
    # can name a network document, and a format a checker could resolve,
    # reaches no listener. The cases share one helper.
    with checker() as check, recording() as server:
        base = server.base
        cases: list[tuple[str, dict[str, object], object, object]] = [
            (
                "a $ref to a network URI",
                {"properties": {"profile": {"$ref": f"{base}/profile.json"}}},
                {"profile": 1},
                None,
            ),
            (
                "a $dynamicRef to a network URI",
                {"properties": {"profile": {"$dynamicRef": f"{base}/dynamic.json"}}},
                {"profile": 1},
                None,
            ),
            (
                "a local $ref under a network $id",
                {
                    "$id": f"{base}/root.json",
                    "properties": {"profile": {"$ref": "profile.json"}},
                },
                {"profile": 1},
                None,
            ),
            (
                "a $schema on the network",
                {"$schema": f"{base}/meta.json", "type": "object"},
                {},
                None,
            ),
            (
                "a uri format",
                {"type": "string", "format": "uri"},
                f"{base}/format.json",
                True,
            ),
        ]
        for name, schema, instance, expected in cases:
            valid, _ = check.verdict({"structuredContent": instance}, schema)
            assert valid is expected, name
            assert server.seen == [], name
        local = {
            "$defs": {"id": {"type": "string"}},
            "properties": {"id": {"$ref": "#/$defs/id"}},
        }
        assert check.verdict({"structuredContent": {"id": 1}}, local)[0] is False
        assert server.seen == []


def test_a_backtracking_pattern_is_cut_off_and_the_helper_carries_on() -> None:
    with checker() as check:
        checked = check.runner.run(
            asyncio.wait_for(
                mcp_schema.checked({"structuredContent": "a" * 40 + "!"}, HOSTILE),
                mcp_schema.ANSWER_SECONDS,
            )
        )
        assert checked["structuredContentValid"] is None
        assert "did not finish" in str(checked["structuredContentError"])
        helper = mcp_schema._HELPER.process
        assert helper is not None and helper.returncode is None
        assert check.verdict({"structuredContent": ["a"]}, STRINGS) == (True, None)
        assert mcp_schema._HELPER.process is helper


def test_a_schema_past_the_depth_bound_is_not_checked() -> None:
    schema: dict[str, object] = {"type": "array"}
    for _ in range(70):
        schema = {"type": "array", "items": schema}
    with checker() as check:
        valid, error = check.verdict({"structuredContent": []}, schema)
    assert valid is None
    assert "deeper" in str(error)


def test_a_result_past_the_bounds_is_not_checked_and_kept_whole() -> None:
    large: dict[str, object] = {"structuredContent": ["a" * 1_048_576]}
    deep: object = []
    for _ in range(70):
        deep = [deep]
    wide = [[] for _ in range(10_001)]
    with checker() as check:
        checked = check.checked(large, STRINGS)
        assert checked["structuredContentValid"] is None
        assert "over 1 MiB" in str(checked["structuredContentError"])
        assert checked["structuredContent"] is large["structuredContent"]
        valid, error = check.verdict({"structuredContent": deep}, {"type": "array"})
        assert valid is None
        assert "structuredContent nests deeper" in str(error)
        valid, error = check.verdict({"structuredContent": wide}, {"type": "array"})
        assert valid is None
        assert "structuredContent has more than" in str(error)


async def cancelled_check() -> asyncio.subprocess.Process:
    """Starts a check that backtracks and cancels it mid-way; returns the
    helper process that was running it."""
    started = asyncio.Event()
    original = mcp_schema._HELPER.started

    async def observed() -> object:
        process = await original()
        started.set()
        return process

    with mock.patch.object(mcp_schema._HELPER, "started", observed):
        slow = asyncio.create_task(
            mcp_schema.checked({"structuredContent": "a" * 40 + "!"}, HOSTILE)
        )
        await started.wait()
        process = mcp_schema._HELPER.process
        assert process is not None
        slow.cancel()
        await asyncio.gather(slow, return_exceptions=True)
    return process


def assert_gone(pid: int) -> None:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return
    raise AssertionError(f"helper {pid} is still running")


def test_a_cancelled_check_leaves_no_helper_running() -> None:
    async def wait_reaped() -> None:
        reaping = tuple(mcp_schema._HELPER.reaped)
        if reaping:
            await asyncio.wait_for(asyncio.gather(*reaping), 10)

    with checker() as check:
        process = check.runner.run(cancelled_check())
        check.runner.run(wait_reaped())
        assert process.returncode is not None
        assert_gone(process.pid)


def test_a_cancelled_check_does_not_answer_the_next() -> None:
    with checker() as check:
        check.runner.run(cancelled_check())
        valid, _ = check.verdict({"structuredContent": [1]}, STRINGS)
    assert valid is False


def answer(method: str, _args: object) -> object:
    """A daemon whose one tool returns a result its schema backtracks on."""
    if method.endswith(".list"):
        return {"operations": [], "next": None}
    if method == "mcp.call":
        return {
            "result": {"content": [], "structuredContent": "a" * 40 + "!"},
            "outputSchema": HOSTILE,
        }
    return None


def test_a_kernel_shutting_down_leaves_no_helper_running() -> None:
    # The helper is busy with a check when the kernel shuts down. The
    # binding's shutdown cleanup kills and reaps it; the kernel's last
    # process-group kill would also reach it, but not a helper in a group of
    # its own, and a busy one notices stdin closing only after its check.
    with contextlib.closing(Kernel(["mcp"], host=answer)) as kernel:
        done = kernel.execute(
            "import asyncio\n"
            "from albedo_plugins import mcp_schema\n"
            "checking = asyncio.ensure_future(mcp.call('s/t'))\n"
            "while mcp_schema._HELPER.process is None:\n"
            "    await asyncio.sleep(0.01)\n"
            "print(mcp_schema._HELPER.process.pid)\n"
        )
        pid = int(str(done.get("output", "")).strip().splitlines()[-1])
        kernel.close()
    assert_gone(pid)
