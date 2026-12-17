"""Regenerate test/harness/cua_spaces_schema.jsonl from a live cua-spacesd.

    CUA_ENV_TOKEN=<token> python3 test/manual/live/cua_spaces_schema.py 100.64.0.16:3211

The oracle test (test/harness/plugins/cua_spaces_oracle_test.py) checks the binding's
protobuf codec against the official cua SDK, and needs the messages of the RPCs
the binding calls without a server to reflect. This reads them through the
binding's own reflection client and keeps the closure of those RPCs' request
and response types, with each field's oneof, so the test can generate valid
messages.
"""

import asyncio
import json
import os
import sys
from pathlib import Path
from typing import Any, override

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "python"))
from albedo_layout import ROOT as PYTHON_ROOT
from albedo_plugins import cua_spaces as spaces

ROOT = PYTHON_ROOT.parent

OUT = ROOT / "test" / "harness" / "cua_spaces_schema.jsonl"
USED = [
    "SystemService/GetCapabilities",
    "HostSpacesService/GetHostSpaces",
    "HostSpacesService/CreateHostSpace",
    "HostSpacesService/DeleteHostSpace",
    "HostSpacesService/SetHostSpacePower",
    "ProcessService/StartProcess",
    "ComputerService/Screenshot",
    "ComputerService/Pointer",
    "ComputerService/Keyboard",
    "FilesystemService/CreateSignedUrl",
    "FilesystemService/Stat",
    "TunnelService/Forward",
    "TunnelService/ListForwards",
    "TunnelService/CloseForward",
]
G = ".google.protobuf."


def _descriptor_schema() -> spaces._Schema:
    """The binding's bootstrap plus the oneof fields it does not need itself."""
    schema, field = spaces._Schema(spaces.BOOTSTRAP), spaces._Field
    schema.define(
        G + "DescriptorProto",
        field("name", 1, spaces.STRING),
        field("field", 2, spaces.MESSAGE, True, G + "FieldDescriptorProto"),
        field("nested_type", 3, spaces.MESSAGE, True, G + "DescriptorProto"),
        field("enum_type", 4, spaces.MESSAGE, True, G + "EnumDescriptorProto"),
        field("options", 7, spaces.MESSAGE, False, G + "MessageOptions"),
        field("oneof_decl", 8, spaces.MESSAGE, True, G + "OneofDescriptorProto"),
    )
    schema.define(G + "OneofDescriptorProto", field("name", 1, spaces.STRING))
    schema.define(
        G + "FieldDescriptorProto",
        field("name", 1, spaces.STRING),
        field("number", 3, spaces.INT32),
        field("label", 4, spaces.INT32),
        field("type", 5, spaces.INT32),
        field("type_name", 6, spaces.STRING),
        field("oneof_index", 9, spaces.INT32),
        field("json_name", 10, spaces.STRING),
        field("proto3_optional", 17, spaces.BOOL),
    )
    return schema


class _Recording(spaces._Schema):
    """A schema that keeps every file descriptor reflection returns."""

    def __init__(self, base: spaces._Schema) -> None:
        super().__init__(base)
        self.blobs: list[bytes] = []

    @override
    def add_file(self, raw: bytes) -> list[str]:
        self.blobs.append(raw)
        return super().add_file(raw)


def _walk_message(
    scope: str,
    message: dict[str, Any],
    messages: dict[str, dict[str, Any]],
    enums: dict[str, dict[str, int]],
) -> None:
    name = f"{scope}.{message['name']}"
    oneofs = [o["name"] for o in message.get("oneof_decl", [])]
    fields = []
    for f in message.get("field", []):
        optional = bool(f.get("proto3_optional"))
        oneof = "" if optional or "oneof_index" not in f else oneofs[f["oneof_index"]]
        fields.append(
            [
                f["name"],
                f["number"],
                f["type"],
                f.get("label") == 3,
                f.get("type_name", ""),
                f.get("json_name", ""),
                oneof,
                optional,
            ]
        )
    map_entry = bool(message.get("options", {}).get("map_entry"))
    messages[name] = {"fields": fields, "map_entry": map_entry}
    for nested in message.get("nested_type", []):
        _walk_message(name, nested, messages, enums)
    for enum in message.get("enum_type", []):
        enums[f"{name}.{enum['name']}"] = {
            v["name"]: v.get("number", 0) for v in enum.get("value", [])
        }


def _collect_descriptors(
    blobs: list[bytes],
) -> tuple[dict[str, dict[str, Any]], dict[str, dict[str, int]]]:
    describe = _descriptor_schema()
    messages: dict[str, dict[str, Any]] = {}
    enums: dict[str, dict[str, int]] = {}
    for raw in blobs:
        file = describe.decode(G + "FileDescriptorProto", raw)
        package = file.field("package", str, "")
        scope = f".{package}" if package else ""
        for message in file.repeated("message_type", spaces._Decoded):
            _walk_message(scope, message, messages, enums)
        for enum in file.repeated("enum_type", spaces._Decoded):
            enums[f"{scope}.{enum['name']}"] = {
                v.required("name", str): v.field("number", int, 0)
                for v in enum.repeated("value", spaces._Decoded)
            }
    return messages, enums


def _reachable_messages(
    messages: dict[str, dict[str, Any]], methods: dict[str, list[str]]
) -> dict[str, dict[str, Any]]:
    kept: dict[str, dict[str, Any]] = {}
    todo = [*pair for pair in methods.values()]
    while todo:
        name = todo.pop()
        if name not in kept:
            kept[name] = messages[name]
            todo += [f[4] for f in messages[name]["fields"] if f[2] == spaces.MESSAGE]
    return kept


async def main(address: str) -> None:
    endpoint = spaces.Endpoint(
        spaces.normalize_url(address), os.environ["CUA_ENV_TOKEN"]
    )
    endpoint.schema = recording = _Recording(spaces.BOOTSTRAP)
    for method in USED:
        await endpoint.method(method)
    messages, enums = _collect_descriptors(recording.blobs)
    methods = {
        m: [
            endpoint.schema.methods[f"cua.env.v1.{m}"].input,
            endpoint.schema.methods[f"cua.env.v1.{m}"].output,
        ]
        for m in USED
    }
    kept = _reachable_messages(messages, methods)
    used_enums = {
        f[4] for m in kept.values() for f in m["fields"] if f[2] == spaces.ENUM
    }
    caps = (await endpoint.call("SystemService/GetCapabilities"))[0]
    source = f"cua-spacesd {caps.get('version')} reflection"
    protocol = [caps.get("protocol_version", 0), caps.get("protocol_revision", 0)]
    records: list[dict[str, object]] = [{"source": source, "protocol": protocol}]
    records += [
        {"method": m, "input": io[0], "output": io[1]} for m, io in methods.items()
    ]
    records += [{"enum": n, "values": enums[n]} for n in sorted(used_enums)]
    records += [{"message": n, **kept[n]} for n in sorted(kept)]
    OUT.write_text("".join(json.dumps(r) + "\n" for r in records), encoding="utf-8")
    print(f"{OUT}: {len(kept)} messages, {len(used_enums)} enums")


asyncio.run(main(sys.argv[1]))
