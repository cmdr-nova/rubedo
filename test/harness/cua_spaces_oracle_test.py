"""The binding's protobuf codec against the official cua SDK, as an oracle.

The cua SDK (PyPI `cua`, a Rust core) encodes proto3 JSON to protobuf and back
with its own compiled cua.env.v1 schema. Its client talks gRPC-Web to a fake
spacesd here: requests the SDK encodes must decode with the binding's codec to
what was asked, and responses the binding encodes must reach the SDK as the
same message. The schema the binding uses comes from
test/harness/cua_spaces_schema.jsonl (regenerate it with
test/manual/cua_spaces_schema.py).

The SDK is not a dependency of the repository and must not share the test's
process: its import name `cua` is the kernel binding's. Point CUA_SDK_PYTHON at
an interpreter that has it (`uv venv /tmp/cua-sdk && uv pip install --python
/tmp/cua-sdk/bin/python cua`); without it these tests skip.
"""

import base64
import datetime
import json
import os
import re
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import IO, Any

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "python"))
sys.path.insert(0, str(ROOT / "test"))
from hypothesis import given, settings  # noqa: E402
from hypothesis import strategies as st  # noqa: E402

import hypothesis_profiles  # noqa: E402
from albedo_plugins import cua_spaces as spaces  # noqa: E402
from cua_spaces_support import FakeSpacesd  # noqa: E402


def _fixture() -> dict[str, Any]:
    """cua_spaces_schema.jsonl as {methods, messages, enums}."""
    out: dict[str, Any] = {"methods": {}, "messages": {}, "enums": {}}
    for line in (
        Path(__file__).with_name("cua_spaces_schema.jsonl").read_text().splitlines()
    ):
        record = json.loads(line)
        if "method" in record:
            out["methods"][record["method"]] = [record["input"], record["output"]]
        elif "message" in record:
            out["messages"][record.pop("message")] = record
        elif "enum" in record:
            out["enums"][record["enum"]] = record["values"]
    return out


FIXTURE = _fixture()
NAME, NUMBER, TYPE, REPEATED, TYPE_NAME, JSON_NAME, ONEOF, OPTIONAL = range(8)
SCHEMA = spaces._Schema(spaces.BOOTSTRAP)
for _name, _message in FIXTURE["messages"].items():
    SCHEMA.define(
        _name,
        *(spaces._Field(*f[: JSON_NAME + 1]) for f in _message["fields"]),
        map_entry=_message["map_entry"],
    )
SCHEMA.enums.update(FIXTURE["enums"])
LONG = {spaces.INT64, spaces.UINT64, spaces.FIXED64, spaces.SFIXED64, spaces.SINT64}
RANGES = {
    spaces.INT32: (-(2**31), 2**31 - 1),
    spaces.SINT32: (-(2**31), 2**31 - 1),
    spaces.SFIXED32: (-(2**31), 2**31 - 1),
    spaces.INT64: (-(2**63), 2**63 - 1),
    spaces.SINT64: (-(2**63), 2**63 - 1),
    spaces.SFIXED64: (-(2**63), 2**63 - 1),
    spaces.UINT32: (0, 2**32 - 1),
    spaces.FIXED32: (0, 2**32 - 1),
    spaces.UINT64: (0, 2**64 - 1),
    spaces.FIXED64: (0, 2**64 - 1),
}
DURATION, TIMESTAMP = ".google.protobuf.Duration", ".google.protobuf.Timestamp"
# StartProcess streams, so the SDK reaches it only via run(); the rest are call_json.
UNARY = [m for m in FIXTURE["methods"] if m != "ProcessService/StartProcess"]


def _fields(type_name: str) -> list[list[Any]]:
    return FIXTURE["messages"][type_name]["fields"]


def _scalar(field: list[Any]) -> st.SearchStrategy:
    kind = field[TYPE]
    if kind in RANGES:
        return st.integers(*RANGES[kind])
    if kind == spaces.ENUM:
        return st.sampled_from(sorted(FIXTURE["enums"][field[TYPE_NAME]]))
    return {
        spaces.BOOL: st.booleans(),
        spaces.STRING: st.text(max_size=6),
        spaces.BYTES: st.binary(max_size=6),
        spaces.FLOAT: st.floats(width=32, allow_nan=False, allow_infinity=False),
        # Short dyadic decimals: the SDK's JSON parser rounds some long decimals
        # to the neighbouring double (1.1719048923725571e-116 arrives one ulp
        # up), which is the SDK's JSON layer, not either codec.
        spaces.DOUBLE: st.integers(-(2**31), 2**31).map(lambda n: n / 64),
    }[kind]


def _value(field: list[Any], depth: int) -> st.SearchStrategy | None:
    """A strategy for one value of field (lists and maps included),
    or None to leave it out."""
    if field[TYPE] != spaces.MESSAGE:
        single = _scalar(field)
    elif field[TYPE_NAME] == DURATION:
        single = st.fixed_dictionaries(
            {"seconds": st.integers(0, 10**9), "nanos": st.integers(0, 999_999_999)}
        )
    elif field[TYPE_NAME] == TIMESTAMP:
        single = st.fixed_dictionaries(
            {
                "seconds": st.integers(0, 253402300799),
                "nanos": st.integers(0, 999_999_999),
            }
        )
    elif FIXTURE["messages"][field[TYPE_NAME]]["map_entry"]:
        key, value = _fields(field[TYPE_NAME])
        values = _value(value, depth)
        return st.dictionaries(
            _scalar(key), st.nothing() if values is None else values, max_size=3
        )
    elif depth == 0:
        return None
    else:
        single = message(field[TYPE_NAME], depth - 1)
    return st.lists(single, max_size=3) if field[REPEATED] else single


def message(type_name: str, depth: int = 2) -> st.SearchStrategy:
    """Dicts of type_name with at most one member of each oneof."""

    @st.composite
    def build(draw: st.DrawFn) -> dict[str, Any]:
        out: dict[str, Any] = {}
        groups: dict[str, list[list[Any]]] = {}
        for field in _fields(type_name):
            if field[ONEOF]:
                groups.setdefault(field[ONEOF], []).append(field)
            elif (strategy := _value(field, depth)) is not None and draw(
                st.integers(0, 3)
            ):
                out[field[NAME]] = draw(strategy)
        for members in groups.values():
            pick = draw(st.sampled_from([None, *members]))
            if pick is not None and (strategy := _value(pick, depth)) is not None:
                out[pick[NAME]] = draw(strategy)
        return out

    return build()


def _json_name(field: list[Any]) -> str:
    return field[JSON_NAME] or field[NAME]


def _rfc3339(value: dict[str, Any]) -> str:
    moment = datetime.datetime.fromtimestamp(value.get("seconds", 0), datetime.UTC)
    return moment.strftime("%Y-%m-%dT%H:%M:%S") + f".{value.get('nanos', 0):09d}Z"


def _timestamp(text: str) -> dict[str, int]:
    """An RFC 3339 time (any offset, up to nine fraction digits) as seconds/nanos."""
    found = re.fullmatch(r"(.{19})(?:\.(\d{1,9}))?(Z|[+-]\d\d:\d\d)", text)
    assert found, text
    stamp, fraction, zone = found.groups()
    moment = datetime.datetime.fromisoformat(
        stamp + ("+00:00" if zone == "Z" else zone)
    )
    return {
        "seconds": int(moment.timestamp()),
        "nanos": int((fraction or "").ljust(9, "0")),
    }


def to_json(type_name: str, value: dict[str, Any]) -> dict[str, Any]:
    """value in proto3 JSON, what the SDK's call_json takes."""
    fields = {f[NAME]: f for f in _fields(type_name)}

    def one(field: list[Any], item: Any) -> Any:
        kind = field[TYPE]
        if kind == spaces.MESSAGE:
            if field[TYPE_NAME] == DURATION:
                return f"{item.get('seconds', 0)}.{item.get('nanos', 0):09d}s"
            if field[TYPE_NAME] == TIMESTAMP:
                return _rfc3339(item)
            return to_json(field[TYPE_NAME], item)
        if kind == spaces.BYTES:
            return base64.b64encode(item).decode()
        return str(item) if kind in LONG else item

    out = {}
    for name, item in value.items():
        field = fields[name]
        entry = FIXTURE["messages"].get(field[TYPE_NAME], {})
        if entry.get("map_entry"):
            key, val = entry["fields"]
            out[_json_name(field)] = {
                json.dumps(k) if key[TYPE] == spaces.BOOL else str(k): one(val, v)
                for k, v in item.items()
            }
        elif field[REPEATED]:
            out[_json_name(field)] = [one(field, x) for x in item]
        else:
            out[_json_name(field)] = one(field, item)
    return out


def from_json(type_name: str, value: dict[str, Any]) -> dict[str, Any]:
    """The SDK's proto3 JSON back in the binding's dict form."""
    fields = {_json_name(f): f for f in _fields(type_name)} | {
        f[NAME]: f for f in _fields(type_name)
    }

    def one(field: list[Any], item: Any) -> Any:
        kind = field[TYPE]
        if kind == spaces.MESSAGE:
            if field[TYPE_NAME] == DURATION:
                seconds, _, nanos = item.rstrip("s").partition(".")
                return {
                    "seconds": int(seconds),
                    "nanos": int((nanos + "000000000")[:9]),
                }
            if field[TYPE_NAME] == TIMESTAMP:
                return _timestamp(item)
            return from_json(field[TYPE_NAME], item)
        if kind == spaces.BYTES:
            return base64.b64decode(item)
        if kind in (spaces.FLOAT, spaces.DOUBLE):
            return float(item)
        return int(item) if kind in RANGES else item

    out = {}
    for key, item in value.items():
        field = fields[key]
        entry = FIXTURE["messages"].get(field[TYPE_NAME], {})
        if entry.get("map_entry"):
            kf, vf = entry["fields"]
            out[field[NAME]] = {
                one(kf, json.loads(k) if kf[TYPE] == spaces.BOOL else k): one(vf, v)
                for k, v in item.items()
            }
        elif field[REPEATED]:
            out[field[NAME]] = [one(field, x) for x in item]
        else:
            out[field[NAME]] = one(field, item)
    return out


def normal(type_name: str, value: dict[str, Any]) -> dict[str, Any]:
    """value without implicit-presence defaults, floats at their wire precision."""
    out = {}
    for field in _fields(type_name):
        if field[NAME] not in value:
            continue
        item = value[field[NAME]]
        entry = FIXTURE["messages"].get(field[TYPE_NAME], {})

        def one(f: list[Any], x: Any) -> Any:
            if f[TYPE] == spaces.MESSAGE:
                return normal(f[TYPE_NAME], x)
            if f[TYPE] == spaces.FLOAT:
                return struct.unpack("<f", struct.pack("<f", x))[0]
            if f[TYPE] == spaces.ENUM and isinstance(x, int):
                return next(
                    (n for n, v in FIXTURE["enums"][f[TYPE_NAME]].items() if v == x), x
                )
            return x

        if entry.get("map_entry"):
            item = {k: one(entry["fields"][1], v) for k, v in item.items()}
        elif field[REPEATED]:
            item = [one(field, x) for x in item]
        else:
            item = one(field, item)
        default = (
            item in ({}, [], 0, "", b"", False)
            and field[TYPE] != spaces.MESSAGE
            or item in ([], {})
            and (field[REPEATED] or entry.get("map_entry"))
        )
        if field[TYPE] == spaces.ENUM and not field[REPEATED]:
            default = FIXTURE["enums"][field[TYPE_NAME]].get(item) == 0
        if default and not (field[ONEOF] or field[OPTIONAL]):
            continue
        out[field[NAME]] = item
    return out


WORKER = r"""
import asyncio, base64, json, os, sys, cua
from cua import _native as n
async def main():
    home = os.environ["CUA_HOME"]
    c = cua.embedded(
        state_dir=home + "/state",
        spaces_home=home,
        teleport_home=home + "/teleport",
    )
    sd = await c.spacesd(os.environ["ORACLE_URL"], "token")
    loop = asyncio.get_running_loop()
    while line := await loop.run_in_executor(None, sys.stdin.readline):
        ask = json.loads(line)
        try:
            if ask["op"] == "call":
                raw = await sd.call_json(ask["method"], json.dumps(ask["request"]))
                out = {"json": json.loads(raw)}
            else:
                done = await sd.run(n.SpacesdCommand(**ask["command"]))
                out = {
                    "code": done.exit.code,
                    "stdout": base64.b64encode(done.stdout).decode(),
                    "stderr": base64.b64encode(done.stderr).decode(),
                }
        except Exception as error:
            out = {"error": f"{type(error).__name__}: {error}"}
        print(json.dumps(out), flush=True)
asyncio.run(main())
"""


@unittest.skipUnless(
    os.environ.get("CUA_SDK_PYTHON"),
    "set CUA_SDK_PYTHON to an interpreter with the cua SDK",
)
class SdkOracleTest(unittest.TestCase):
    server: FakeSpacesd
    worker: subprocess.Popen[str]
    to_worker: IO[str]
    from_worker: IO[str]

    @classmethod
    def setUpClass(cls) -> None:
        cls.server = FakeSpacesd()
        home = tempfile.mkdtemp(prefix="cua-sdk-oracle-")
        env = {
            **os.environ,
            "CUA_HOME": home,
            "ORACLE_URL": cls.server.url,
            # No CLI download on import, no daemon started on demand, no telemetry.
            "CUA_BIN": "/usr/bin/false",
            "DO_NOT_TRACK": "1",
            "CUA_TELEMETRY": "0",
        }
        cls.worker = subprocess.Popen(
            [os.environ["CUA_SDK_PYTHON"], "-c", WORKER],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            text=True,
            env=env,
        )
        assert cls.worker.stdin and cls.worker.stdout
        cls.to_worker, cls.from_worker = cls.worker.stdin, cls.worker.stdout

    @classmethod
    def tearDownClass(cls) -> None:
        cls.to_worker.close()
        cls.worker.wait(10)
        cls.server.close()

    def ask(self, **request: object) -> dict[str, Any]:
        self.to_worker.write(json.dumps(request) + "\n")
        self.to_worker.flush()
        line = self.from_worker.readline()
        if not line:
            raise unittest.SkipTest(
                "the cua SDK worker exited; is cua installed for CUA_SDK_PYTHON?"
            )
        return json.loads(line)

    @settings(max_examples=hypothesis_profiles.cases(40))
    @given(st.data())
    def test_requests_the_sdk_encodes_decode_to_what_was_asked(
        self, data: st.DataObject
    ) -> None:
        for method in UNARY:
            request_type = FIXTURE["methods"][method][0]
            request = data.draw(message(request_type))
            answer = self.ask(
                op="call", method=method, request=to_json(request_type, request)
            )
            self.assertNotIn("error", answer)
            decoded = SCHEMA.decode(
                request_type, self.server.received[f"cua.env.v1.{method}"]
            )
            self.assertEqual(
                normal(request_type, decoded), normal(request_type, request), method
            )

    @settings(max_examples=hypothesis_profiles.cases(40))
    @given(st.data())
    def test_responses_we_encode_reach_the_sdk_unchanged(
        self, data: st.DataObject
    ) -> None:
        for method in UNARY:
            response_type = FIXTURE["methods"][method][1]
            response = data.draw(message(response_type))
            self.server.answers[f"cua.env.v1.{method}"] = [
                SCHEMA.encode(response_type, response)
            ]
            answer = self.ask(op="call", method=method, request={})
            self.assertNotIn("error", answer)
            got = from_json(response_type, answer["json"])
            self.assertEqual(
                normal(response_type, got), normal(response_type, response), method
            )

    @settings(max_examples=hypothesis_profiles.cases(30))
    @given(
        st.text(min_size=1, max_size=8),
        st.lists(st.text(max_size=6), max_size=3),
        st.lists(
            st.tuples(st.booleans(), st.binary(min_size=1, max_size=8)), max_size=4
        ),
        st.integers(-(2**31), 2**31 - 1),
    )
    def test_process_events_we_encode_fold_into_the_sdks_output(
        self, program: str, args: list[str], chunks: list[tuple[bool, bytes]], code: int
    ) -> None:
        # Offsets count the bytes of both streams, as spacesd sends them; the SDK
        # drops a chunk whose offset it has already seen.
        events: list[dict[str, Any]] = [{"event": {"start": {"pid": 1}}}]
        offset = 0
        for err, chunk in chunks:
            events.append(
                {
                    "event": {
                        "data": {"offset": offset, "stderr" if err else "stdout": chunk}
                    }
                }
            )
            offset += len(chunk)
        events.append({"event": {"end": {"exit_code": code}}})
        self.server.answers["cua.env.v1.ProcessService/StartProcess"] = [
            SCHEMA.encode(".cua.env.v1.StartProcessResponse", e) for e in events
        ]
        answer = self.ask(op="run", command={"program": program, "args": args})
        self.assertNotIn("error", answer)
        sent = SCHEMA.decode(
            ".cua.env.v1.StartProcessRequest",
            self.server.received["cua.env.v1.ProcessService/StartProcess"],
        )
        self.assertEqual(
            (sent["config"]["command"], sent["config"].get("args", [])), (program, args)
        )
        self.assertEqual(
            (
                answer["code"],
                base64.b64decode(answer["stdout"]),
                base64.b64decode(answer["stderr"]),
            ),
            (
                code,
                b"".join(c for err, c in chunks if not err),
                b"".join(c for err, c in chunks if err),
            ),
        )


if __name__ == "__main__":
    unittest.main()
