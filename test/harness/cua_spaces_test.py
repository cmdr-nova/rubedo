"""The cua.spaces wire layer: protobuf codec, gRPC-Web frames and HTTP bodies.

The binding hand-writes the protobuf wire format because the kernel ships no
protobuf library, and reads gRPC-Web and HTTP/1.1 itself so the same code runs
over TCP and over a computer's WebSocket tunnel, keeping connections alive
between requests. Live calls exercise one server and its encoder; these
properties cover every scalar type, the packed encoding prost uses for repeated
scalars, back-to-back responses in arbitrary pieces and truncated frames, which a
live session meets only by chance.
"""

import asyncio
import json
import struct
import sys
import unittest
import warnings
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "python"))
sys.path.insert(0, str(ROOT / "test"))
sys.path.insert(0, str(ROOT / "test" / "harness"))
from hypothesis import example, given, settings  # noqa: E402
from hypothesis import strategies as st  # noqa: E402

import hypothesis_profiles  # noqa: E402
from albedo_plugins import cua_spaces as spaces  # noqa: E402
from albedo_plugins.cua import CuaError  # noqa: E402
from cua_spaces_support import FakeSpacesd  # noqa: E402
from kernel_owner_support import Kernel  # noqa: E402

F = spaces._Field


class PreloadTest(unittest.TestCase):
    def test_a_kernel_loads_cua_spaces_only_when_spaces_is_used(self) -> None:
        """Importing cua_spaces with the cua plugin cost each kernel that loads
        the plugin about 350 KB of heap, whether or not it uses Spaces."""
        kernel = Kernel(modules=("cua",))
        self.addCleanup(kernel.close)
        loaded = "print('albedo_plugins.cua_spaces' in sys.modules)"
        boot = kernel.execute("import sys\n" + loaded)
        self.assertEqual(boot["output"].strip(), "False", boot)
        used = kernel.execute("print(cua.spaces)\n" + loaded)
        self.assertIn("<cua.spaces", used["output"], used)
        self.assertTrue(used["output"].strip().endswith("True"), used)


T = ".test."


def _schema() -> spaces._Schema:
    schema = spaces._Schema(spaces.BOOTSTRAP)
    scalars = [
        ("double", spaces.DOUBLE),
        ("float", spaces.FLOAT),
        ("int64", spaces.INT64),
        ("uint64", spaces.UINT64),
        ("int32", spaces.INT32),
        ("fixed64", spaces.FIXED64),
        ("fixed32", spaces.FIXED32),
        ("bool", spaces.BOOL),
        ("string", spaces.STRING),
        ("bytes", spaces.BYTES),
        ("uint32", spaces.UINT32),
        ("sfixed32", spaces.SFIXED32),
        ("sfixed64", spaces.SFIXED64),
        ("sint32", spaces.SINT32),
        ("sint64", spaces.SINT64),
    ]
    fields = [F(name, n, kind) for n, (name, kind) in enumerate(scalars, 1)]
    fields += [
        F(f"many_{name}", n + 100, kind, True)
        for n, (name, kind) in enumerate(scalars, 1)
    ]
    fields += [
        F("color", 40, spaces.ENUM, False, T + "Color"),
        F("colors", 41, spaces.ENUM, True, T + "Color"),
        F("child", 42, spaces.MESSAGE, False, T + "All"),
        F("labels", 43, spaces.MESSAGE, True, T + "All.LabelsEntry"),
        F("wait", 44, spaces.MESSAGE, False, ".google.protobuf.Duration"),
    ]
    schema.define(T + "All", *fields)
    schema.define(
        T + "All.LabelsEntry",
        F("key", 1, spaces.STRING),
        F("value", 2, spaces.STRING),
        map_entry=True,
    )
    schema.define(
        ".google.protobuf.Duration",
        F("seconds", 1, spaces.INT64),
        F("nanos", 2, spaces.INT32),
    )
    schema.enums[T + "Color"] = {
        "COLOR_UNSPECIFIED": 0,
        "COLOR_RED": 1,
        "COLOR_DEEP_BLUE": 2,
    }
    return schema


SCHEMA = _schema()
BITS = {
    "int32": 31,
    "int64": 63,
    "sint32": 31,
    "sint64": 63,
    "sfixed32": 31,
    "sfixed64": 63,
}
UNSIGNED = {"uint32": 32, "uint64": 64, "fixed32": 32, "fixed64": 64}


def _scalar(name: str) -> st.SearchStrategy:
    if name in BITS:
        return st.integers(-(2 ** BITS[name]), 2 ** BITS[name] - 1)
    if name in UNSIGNED:
        return st.integers(0, 2 ** UNSIGNED[name] - 1)
    return {
        "double": st.floats(allow_nan=False),
        "float": st.floats(allow_nan=False, width=32),
        "bool": st.booleans(),
        "string": st.text(),
        "bytes": st.binary(),
    }[name]


SCALARS = [
    f.name
    for f in SCHEMA.messages[T + "All"].fields.values()
    if f.number < 40 and not f.repeated
]


def _message(depth: int) -> st.SearchStrategy:
    parts = {name: _scalar(name) for name in SCALARS}
    parts |= {
        f"many_{name}": st.lists(_scalar(name), min_size=1, max_size=4)
        for name in SCALARS
    }
    parts["color"] = st.sampled_from(
        ["COLOR_UNSPECIFIED", "COLOR_RED", "COLOR_DEEP_BLUE"]
    )
    parts["colors"] = st.lists(
        st.sampled_from(["COLOR_RED", "COLOR_DEEP_BLUE"]), min_size=1
    )
    parts["labels"] = st.dictionaries(
        st.text(max_size=5), st.text(max_size=5), min_size=1
    )
    if depth:
        parts["child"] = _message(depth - 1)
    return st.fixed_dictionaries({}, optional=parts)


def _leb128(value: int) -> bytes:
    """A reference varint, written independently of the binding's encoder."""
    value %= 1 << 64
    out = bytearray()
    while True:
        out.append((value & 0x7F) | (0x80 if value > 0x7F else 0))
        value >>= 7
        if not value:
            return bytes(out)


class CodecTest(unittest.TestCase):
    @settings(max_examples=hypothesis_profiles.cases(150))
    @given(_message(2))
    def test_every_field_type_survives_a_round_trip(
        self, value: dict[str, Any]
    ) -> None:
        encoded = SCHEMA.encode(T + "All", value)
        self.assertEqual(SCHEMA.decode(T + "All", encoded), value)

    @settings(max_examples=hypothesis_profiles.cases(100))
    @given(
        st.sampled_from(
            [
                "int32",
                "int64",
                "uint64",
                "sint32",
                "sint64",
                "bool",
                "double",
                "fixed32",
            ]
        ),
        st.data(),
    )
    def test_packed_repeated_scalars_decode_like_unpacked_ones(
        self, name: str, data: st.DataObject
    ) -> None:
        items = data.draw(st.lists(_scalar(name), min_size=1, max_size=8))
        spec = SCHEMA.messages[T + "All"].by_name[f"many_{name}"]
        if spec.type in spaces._FIXED:
            body = b"".join(struct.pack(spaces._FIXED[spec.type], v) for v in items)
        elif spec.type in (spaces.SINT32, spaces.SINT64):
            body = b"".join(_leb128(2 * v if v >= 0 else -2 * v - 1) for v in items)
        else:
            body = b"".join(_leb128(int(v)) for v in items)
        packed = _leb128(spec.number << 3 | 2) + _leb128(len(body)) + body
        self.assertEqual(SCHEMA.decode(T + "All", packed), {spec.name: items})

    def test_enums_take_short_names_and_durations_take_seconds(self) -> None:
        encoded = SCHEMA.encode(T + "All", {"color": "deep_blue", "wait": 1.25})
        self.assertEqual(
            SCHEMA.decode(T + "All", encoded),
            {"color": "COLOR_DEEP_BLUE", "wait": {"seconds": 1, "nanos": 250_000_000}},
        )

    def test_an_unknown_field_names_the_fields_there_are(self) -> None:
        with self.assertRaises(CuaError) as raised:
            SCHEMA.encode(T + "All", {"colour": "red"})
        self.assertEqual(raised.exception.code, "invalid_request")
        self.assertIn("color", str(raised.exception))

    def test_a_status_from_spacesd_carries_its_error_info(self) -> None:
        # The details vassago's spacesd sent for a request without a token,
        # base64 without padding as gRPC metadata carries it.
        packed = (
            "CBASH21pc3Npbmcgb3IgaW52YWxpZCBiZWFyZXIgdG9rZW4aTwoodHlwZS5nb29nbGVhcGlz"
            "LmNvbS9jdWEuZW52LnYxLkVycm9ySW5mbxIjCAESH21pc3Npbmcgb3IgaW52YWxpZCBiZWFyZXIgdG9rZW4"
        )
        schema = spaces._Schema(spaces.BOOTSTRAP)
        schema.define(
            ".cua.env.v1.ErrorInfo",
            F("reason", 1, spaces.ENUM, False, ".cua.env.v1.ErrorReason"),
            F("message", 2, spaces.STRING),
        )
        schema.enums[".cua.env.v1.ErrorReason"] = {"ERROR_REASON_UNAUTHENTICATED": 1}
        trailers = {
            "grpc-status": "16",
            "grpc-message": "missing%20or%20invalid%20bearer%20token",
            "grpc-status-details-bin": packed,
        }
        error = spaces._status_error(trailers, "SystemService/GetCapabilities", schema)
        assert isinstance(error, CuaError)
        self.assertEqual(str(error), "missing or invalid bearer token")
        self.assertEqual(error.code, "unauthenticated")
        self.assertEqual(error.details["reason"], "ERROR_REASON_UNAUTHENTICATED")


class FramingTest(unittest.TestCase):
    @settings(max_examples=hypothesis_profiles.cases(100))
    @given(
        st.lists(st.binary(max_size=64), max_size=5),
        st.dictionaries(
            st.from_regex(r"[a-z][a-z-]{0,10}", fullmatch=True),
            st.from_regex(r"[ -~]{0,20}", fullmatch=True).map(str.strip),
        ),
    )
    def test_grpc_web_frames_parse_back(
        self, messages: list[bytes], trailers: dict[str, str]
    ) -> None:
        trailer = "\r\n".join(f"{k}: {v}" for k, v in trailers.items()).encode()
        frames = [spaces.grpc_frame(m) for m in messages] + [
            spaces.grpc_frame(trailer, trailer=True)
        ]
        body = b"".join(frames)
        self.assertEqual(spaces.grpc_frames(body), (messages, trailers))

    @settings(max_examples=hypothesis_profiles.cases(100))
    @given(st.lists(st.binary(max_size=32), min_size=1, max_size=4), st.data())
    def test_a_body_cut_inside_a_frame_is_refused(
        self, messages: list[bytes], data: st.DataObject
    ) -> None:
        frames = [spaces.grpc_frame(m) for m in messages]
        body = b"".join(frames)
        boundaries = {sum(len(f) for f in frames[:i]) for i in range(len(frames) + 1)}
        cut = data.draw(
            st.integers(1, len(body) - 1).filter(lambda n: n not in boundaries)
        )
        with self.assertRaises(ValueError):
            spaces.grpc_frames(body[:cut])

    @settings(max_examples=hypothesis_profiles.cases(100))
    @given(
        st.lists(
            st.tuples(
                st.binary(max_size=200),
                st.booleans(),
                st.lists(st.integers(1, 64), max_size=6),
            ),
            min_size=1,
            max_size=4,
        ),
        st.lists(st.integers(1, 97), max_size=40),
    )
    def test_responses_on_one_connection_come_back_whole(
        self, responses: list[tuple[bytes, bool, list[int]]], deliveries: list[int]
    ) -> None:
        wire = b""
        for body, chunked, cuts in responses:
            if chunked:
                pieces, pos = [], 0
                for size in cuts + [len(body)]:
                    if pos < len(body):
                        pieces.append(body[pos : pos + size])
                        pos += size
                wire += b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
                wire += b"".join(b"%x\r\n%s\r\n" % (len(p), p) for p in pieces)
                wire += b"0\r\ngrpc-status: 0\r\n\r\n"
            else:
                wire += b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n%s" % (
                    len(body),
                    body,
                )
        connection = spaces._Connection(_Pieces(wire, deliveries))
        got = [asyncio.run(connection.response())[2:] for _ in responses]
        self.assertEqual(got, [(body, True) for body, _, _ in responses])
        self.assertEqual(connection.buffer, b"")

    def test_a_response_cut_short_is_refused(self) -> None:
        wire = b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nabc"
        with self.assertRaises(ConnectionError):
            asyncio.run(spaces._Connection(_Pieces(wire, [])).response())

    def test_a_response_without_length_ends_the_connection(self) -> None:
        wire = b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nall of it"
        answer = asyncio.run(spaces._Connection(_Pieces(wire, [4])).response())
        self.assertEqual(answer[2:], (b"all of it", False))


class _Lost:
    """A channel lost before writing (send raises _NotSent) or right after it."""

    def __init__(self, unwritten: bool) -> None:
        self.unwritten, self.written = unwritten, False

    async def send(self, data: bytes) -> None:
        if self.unwritten:
            raise spaces._NotSent("gone before sending")
        self.written = True

    async def receive(self) -> bytes:
        return b""

    async def close(self) -> None:
        pass


class _Scripted(spaces.Endpoint):
    """An endpoint whose connections are the given channels, in order."""

    def __init__(self, channels: list[Any]) -> None:
        super().__init__("http://127.0.0.1:9", None)
        self.channels, self.opened = channels, 0

    async def _open(self, timeout: float) -> Any:  # noqa: ASYNC109
        self.opened += 1
        return self.channels.pop(0)


class _Pieces:
    """A channel delivering wire in given piece sizes, then the rest, then EOF."""

    def __init__(self, wire: bytes, sizes: list[int]) -> None:
        self.wire, self.sizes = wire, list(sizes)

    async def send(self, data: bytes) -> None:
        pass

    async def receive(self) -> bytes:
        size = self.sizes.pop(0) if self.sizes else len(self.wire)
        piece, self.wire = self.wire[:size], self.wire[size:]
        return piece

    async def close(self) -> None:
        pass


class AddressTest(unittest.TestCase):
    def test_addresses_default_to_the_spacesd_port(self) -> None:
        self.assertEqual(spaces.normalize_url("100.64.0.16"), "http://100.64.0.16:3211")
        self.assertEqual(spaces.normalize_url("box:4000"), "http://box:4000")
        self.assertEqual(
            spaces.normalize_url("http://[fd7a::1]"), "http://[fd7a::1]:3211"
        )
        with self.assertRaises(CuaError):
            spaces.normalize_url("http://box:3211/m/relay-id")

    def test_the_computers_table_must_map_names_to_addresses(self) -> None:
        self.assertEqual(
            spaces.parse_computers({"vassago": "100.64.0.16:3211"}),
            {"vassago": "http://100.64.0.16:3211"},
        )
        for bad in ("vassago=100.64.0.16", {"vassago": 3211}):
            with self.assertRaises(CuaError):
                spaces.parse_computers(bad)
        self.assertEqual(
            spaces.token_variable("mac-mini.lan"), "CUA_ENV_TOKEN_MAC_MINI_LAN"
        )


def _capabilities_file() -> bytes:
    """A reflected file with GetCapabilities and one other RPC, as spacesd serves."""
    capabilities = [
        {"name": "protocol_version", "number": 2, "label": 1, "type": spaces.UINT32},
        {"name": "protocol_revision", "number": 3, "label": 1, "type": spaces.UINT32},
    ]
    p = ".cua.env.v1."
    return spaces.BOOTSTRAP.encode(
        ".google.protobuf.FileDescriptorProto",
        {
            "name": "fake/system.proto",
            "package": "cua.env.v1",
            "message_type": [
                {"name": "Empty"},
                {"name": "GetCapabilitiesResponse", "field": capabilities},
            ],
            "service": [
                {
                    "name": "SystemService",
                    "method": [
                        {
                            "name": "GetCapabilities",
                            "input_type": p + "Empty",
                            "output_type": p + "GetCapabilitiesResponse",
                        }
                    ],
                },
                {
                    "name": "HostSpacesService",
                    "method": [
                        {
                            "name": name,
                            "input_type": p + "Empty",
                            "output_type": p + "Empty",
                        }
                        for name in ("GetHostSpaces", "DeleteHostSpace")
                    ],
                },
            ],
        },
    )


class ProtocolTest(unittest.TestCase):
    server: FakeSpacesd

    @classmethod
    def setUpClass(cls) -> None:
        cls.server = FakeSpacesd([_capabilities_file()])

    @classmethod
    def tearDownClass(cls) -> None:
        cls.server.close()

    def test_the_fixture_was_read_from_the_protocol_the_binding_targets(self) -> None:
        fixture = Path(__file__).with_name("cua_spaces_schema.jsonl")
        first = json.loads(fixture.read_text().splitlines()[0])
        self.assertEqual(tuple(first["protocol"]), spaces.PROTOCOL)

    @settings(max_examples=hypothesis_profiles.cases(60))
    @given(st.integers(0, 3), st.integers(0, 30))
    @example(*spaces.PROTOCOL)
    @example(spaces.PROTOCOL[0], spaces.PROTOCOL[1] + 1)
    @example(spaces.PROTOCOL[0], spaces.PROTOCOL[1] - 1)
    @example(spaces.PROTOCOL[0] + 1, spaces.PROTOCOL[1])
    def test_a_server_protocol_is_read_once_and_judged_on_every_call(
        self, version: int, revision: int
    ) -> None:
        caps = {"protocol_version": version, "protocol_revision": revision}
        self.server.answers[spaces.CAPABILITIES] = [_encode_caps(caps)]
        before = self.server.calls[spaces.CAPABILITIES]
        endpoint = spaces.Endpoint(self.server.url, "token")
        newer = version == spaces.PROTOCOL[0] and revision > spaces.PROTOCOL[1]
        usable = version == spaces.PROTOCOL[0] and revision >= spaces.PROTOCOL[1]

        async def twice() -> list[object]:
            outcomes: list[object] = []
            for _ in range(2):
                try:
                    outcomes.append(
                        await endpoint.call("HostSpacesService/GetHostSpaces")
                    )
                except CuaError as error:
                    outcomes.append(error)
            for connection, _ in endpoint._idle:
                await connection.close()
            return outcomes

        with warnings.catch_warnings(record=True) as caught:
            warnings.simplefilter("always")
            outcomes = asyncio.run(twice())
        self.assertEqual(self.server.calls[spaces.CAPABILITIES] - before, 1)
        self.assertEqual(
            [w.category for w in caught], [RuntimeWarning] if newer else []
        )
        for outcome in outcomes:
            if usable:
                self.assertEqual(outcome, [{}])
            else:
                assert isinstance(outcome, CuaError)
                self.assertEqual(outcome.code, "protocol_mismatch")
                self.assertEqual(
                    (outcome.details["built_against"], outcome.details["server"]),
                    (
                        f"{spaces.PROTOCOL[0]}.{spaces.PROTOCOL[1]}",
                        f"{version}.{revision}",
                    ),
                )


READ = "HostSpacesService/GetHostSpaces"
WRITE = "HostSpacesService/DeleteHostSpace"


class RetryTest(unittest.TestCase):
    """A request lost with its connection is resent only when it cannot run twice."""

    def setUp(self) -> None:
        self.server = FakeSpacesd([_capabilities_file()])
        self.server.answers[spaces.CAPABILITIES] = [
            _encode_caps(
                dict(
                    zip(
                        ("protocol_version", "protocol_revision"),
                        spaces.PROTOCOL,
                        strict=True,
                    )
                )
            )
        ]
        self.endpoint = spaces.Endpoint(self.server.url, "token")

    def tearDown(self) -> None:
        asyncio.run(self.endpoint.close())
        self.server.close()

    def calls(self, method: str) -> int:
        return self.server.calls[f"cua.env.v1.{method}"]

    def run_calls(self, *methods: str, pause: float = 0.0) -> list[object]:
        async def go() -> list[object]:
            outcomes: list[object] = []
            for method in methods:
                try:
                    outcomes.append(await self.endpoint.call(method))
                except CuaError as error:
                    outcomes.append(error.code)
                await asyncio.sleep(pause)
            await self.endpoint.close()
            return outcomes

        return asyncio.run(go())

    def test_a_connection_closed_while_idle_is_replaced_before_sending(self) -> None:
        self.server.close_after.add(f"cua.env.v1.{WRITE}")
        self.assertEqual(self.run_calls(WRITE, WRITE, pause=0.2), [[{}], [{}]])
        self.assertEqual(self.calls(WRITE), 2)

    def test_a_mutating_request_lost_after_sending_is_not_sent_again(self) -> None:
        self.server.drop[f"cua.env.v1.{WRITE}"] = 1
        self.assertEqual(self.run_calls(READ, WRITE), [[{}], "unreachable"])
        self.assertEqual(self.calls(WRITE), 1)

    def test_a_read_only_request_lost_after_sending_is_sent_once_more(self) -> None:
        self.server.drop[f"cua.env.v1.{READ}"] = 1
        self.assertEqual(self.run_calls(READ, READ), [[{}], [{}]])
        self.assertEqual(self.calls(READ), 3)
        self.server.drop[f"cua.env.v1.{READ}"] = 2
        self.assertEqual(self.run_calls(READ), ["unreachable"])
        self.assertEqual(self.calls(READ), 5)

    def test_only_an_unwritten_or_read_only_request_is_sent_again(self) -> None:
        answered = b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
        for read_only, unwritten, expected in [
            (False, True, (200, 2)),
            (False, False, ("unreachable", 1)),
            (True, True, (200, 2)),
            (True, False, (200, 2)),
        ]:
            with self.subTest(read_only=read_only, unwritten=unwritten):
                first = _Lost(unwritten)
                endpoint = _Scripted([first, _Pieces(answered, [])])
                try:
                    outcome = asyncio.run(
                        endpoint.request("POST", "/x", read_only=read_only)
                    )[0]
                except CuaError as error:
                    outcome = error.code
                self.assertEqual((outcome, endpoint.opened), expected)
                self.assertEqual(first.written, not unwritten)


def _encode_caps(caps: dict[str, int]) -> bytes:
    fields = [
        F("protocol_version", 2, spaces.UINT32),
        F("protocol_revision", 3, spaces.UINT32),
    ]
    schema = spaces._Schema()
    schema.define(".caps", *fields)
    return schema.encode(".caps", caps)


if __name__ == "__main__":
    unittest.main()
