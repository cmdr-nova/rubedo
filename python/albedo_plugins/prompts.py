"""Explicit reusable prompt values; they are resolved before agent creation."""

from __future__ import annotations

import json
from dataclasses import dataclass
from typing import Sequence, cast

from albedo_api import Host, PythonApi

host: Host
PROMPT_METADATA_LIMIT = 8192


@dataclass(frozen=True)
class PromptSource:
    """Descriptive provenance only; never a lookup or authorization token."""

    name: str
    path: str
    workspace: str | None = None
    id: str | None = None
    revision: int | None = None

    def __post_init__(self) -> None:
        if not isinstance(self.name, str) or not isinstance(self.path, str):
            raise TypeError("prompt source name and path must be strings")
        if self.workspace is not None and not isinstance(self.workspace, str):
            raise TypeError("prompt source workspace must be str or None")
        if self.id is not None and not isinstance(self.id, str):
            raise TypeError("prompt source id must be str or None")
        if self.revision is not None and type(self.revision) is not int:
            raise TypeError("prompt source revision must be int or None")

    def encode(self) -> dict[str, object]:
        return {
            "name": self.name,
            "path": self.path,
            "workspace": self.workspace,
            "id": self.id,
            "revision": self.revision,
        }


@dataclass(frozen=True)
class CompactionPolicy:
    mode: str
    instructions: str

    def __post_init__(self) -> None:
        if not isinstance(self.mode, str) or not isinstance(self.instructions, str):
            raise TypeError("compaction mode and instructions must be strings")

    def encode(self) -> dict[str, str]:
        return {"mode": self.mode, "instructions": self.instructions}


@dataclass(frozen=True)
class PromptSet:
    """An immutable system prompt and/or compaction policy with provenance."""

    system: str | None = None
    compaction: CompactionPolicy | None = None
    sources: tuple[PromptSource, ...] = ()

    def __post_init__(self) -> None:
        if not isinstance(self.sources, (list, tuple)):
            raise TypeError("sources must be a list or tuple of PromptSource values")
        object.__setattr__(self, "sources", tuple(self.sources))
        _validate(self)

    def encode(self) -> dict[str, object]:
        return {
            "system": self.system,
            "compaction": self.compaction.encode() if self.compaction else None,
            "sources": [source.encode() for source in self.sources],
        }

    def metadata(self) -> dict[str, object]:
        return {
            "has_system": bool(self.system and self.system.strip()),
            "has_compaction": self.compaction is not None,
            "sources": [source.encode() for source in self.sources],
        }


PromptLike = str | PromptSet


def normalize(value: PromptLike) -> PromptSet:
    """Normalize a literal string without looking up provenance or catalogs."""
    if isinstance(value, str):
        return PromptSet(system=value)
    if not isinstance(value, PromptSet):
        raise TypeError("prompts must be a str or PromptSet")
    _validate(value)
    return value


def _validate(value: PromptSet) -> None:
    if value.system is not None and not isinstance(value.system, str):
        raise TypeError("system prompt must be str or None")
    if value.compaction is not None and not isinstance(
        value.compaction, CompactionPolicy
    ):
        raise TypeError("compaction must be a CompactionPolicy or None")
    if value.system is not None and not value.system.strip():
        raise ValueError("system prompt must be non-blank")
    if value.system is None and value.compaction is None:
        raise ValueError("prompts must contain a system prompt or compaction policy")
    if value.system is not None:
        if len(value.system.encode("utf-8")) > 1_048_576:
            raise ValueError("system prompt is at most 1 MiB UTF-8")
    if value.compaction is not None:
        if not isinstance(value.compaction.mode, str) or not isinstance(
            value.compaction.instructions, str
        ):
            raise TypeError("compaction mode and instructions must be strings")
        if value.compaction.mode not in ("augment", "replace_system"):
            raise ValueError("compaction mode must be augment or replace_system")
        if (
            not value.compaction.instructions.strip()
            or len(value.compaction.instructions.encode("utf-8")) > 32768
        ):
            raise ValueError(
                "compaction instructions must be non-blank and at most 32768 UTF-8 bytes"
            )
    if len(value.sources) > 32:
        raise ValueError("prompts have at most 32 sources")
    for source in value.sources:
        if not isinstance(source, PromptSource):
            raise TypeError("sources must contain PromptSource values")
        for key, item, limit, optional in (
            ("name", source.name, 128, False),
            ("path", source.path, 4096, False),
            ("workspace", source.workspace, 4096, True),
            ("id", source.id, 64, True),
        ):
            if item is None and optional:
                continue
            if not isinstance(item, str):
                raise TypeError(f"source {key} must be a string")
            if len(item.encode()) > limit or any(
                ord(c) < 32 or ord(c) == 127 for c in item
            ):
                raise ValueError(
                    f"source {key} exceeds its metadata limit or contains controls"
                )
        if source.revision is not None and (
            type(source.revision) is not int or source.revision <= 0
        ):
            raise ValueError("source revision must be a positive integer")
    metadata = json.dumps(
        value.metadata(), ensure_ascii=False, separators=(",", ":")
    ).encode("utf-8")
    if len(metadata) > PROMPT_METADATA_LIMIT:
        raise ValueError("encoded prompt metadata exceeds 8192 bytes")
    encoded = json.dumps(value.encode(), ensure_ascii=False, separators=(",", ":"))
    if len(encoded.encode("utf-8")) > 1_048_576:
        raise ValueError("encoded prompts must be at most 1 MiB")


def compose(*values: PromptLike) -> PromptSet:
    """Combine prompt strings/sets; merged source provenance is descriptive and derived."""
    pieces: list[str] = []
    sources: list[PromptSource] = []
    policy: CompactionPolicy | None = None
    system_bytes = 0

    for raw in values:
        item = normalize(raw)
        if len(sources) + len(item.sources) > 32:
            raise ValueError("prompts have at most 32 sources")
        sources.extend(item.sources)
        if item.compaction is not None:
            if policy is not None:
                raise ValueError("compose accepts at most one compaction policy")
            policy = item.compaction
        if item.system:
            separator_bytes = 2 if pieces else 0
            system_bytes += len(item.system.encode("utf-8")) + separator_bytes
            if system_bytes > 1_048_576:
                raise ValueError("system prompt is at most 1 MiB UTF-8")
            pieces.append(item.system)

    derived = tuple(PromptSource(s.name, s.path, s.workspace) for s in sources)
    return PromptSet(
        "\n\n".join(pieces) if pieces else None,
        policy,
        derived,
    )


async def load_files(paths: Sequence[str]) -> PromptSet:
    """Read explicit UTF-8 Markdown files; no frontmatter or templates are interpreted."""
    if isinstance(paths, (str, bytes)) or not isinstance(paths, Sequence) or not paths:
        raise TypeError("load_files(paths) requires a non-empty sequence of paths")
    if len(paths) > 32 or any(
        not isinstance(path, str) or not path.strip() for path in paths
    ):
        raise ValueError("load_files accepts 1 to 32 non-empty paths")
    result = cast(
        dict[str, object], await host("prompts.load_files", {"paths": list(paths)})
    )
    sources = tuple(
        PromptSource(**cast(dict, item)) for item in cast(list, result["sources"])
    )
    return PromptSet(cast(str, result["system"]), sources=sources)


class Prompts:
    PromptSet = PromptSet
    PromptSource = PromptSource
    CompactionPolicy = CompactionPolicy
    compose = staticmethod(compose)
    load_files = staticmethod(load_files)


async def setup(api: PythonApi) -> dict[str, object]:
    global host
    host = api.host
    return {"prompts": Prompts()}
