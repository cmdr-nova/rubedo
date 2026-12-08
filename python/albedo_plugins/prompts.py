"""Explicit reusable prompt values; they are resolved before agent creation."""

from collections.abc import Awaitable, Sequence
from dataclasses import dataclass

from albedo_api import Host, PythonApi
from albedo_api import resolved as _resolved
from albedo_prompt_values import PROMPT_METADATA_LIMIT as PROMPT_METADATA_LIMIT
from albedo_prompt_values import CompactionPolicy, PromptSet, PromptSource, compose
from albedo_prompt_values import normalize as normalize


@dataclass
class _State:
    host: Host | None = None


_STATE = _State()


def _host() -> Host:
    if _STATE.host is None:
        raise RuntimeError("prompts plugin not initialized")
    return _STATE.host


def _as_dict(value: object, label: str) -> dict[str, object]:
    if not isinstance(value, dict):
        raise TypeError(f"expected dict for {label}, got {type(value).__name__}")
    return value


def _prompt_source(raw: object) -> PromptSource:
    data = _as_dict(raw, "prompt source")
    name = data["name"]
    path = data["path"]
    workspace = data.get("workspace")
    source_id = data.get("id")
    revision = data.get("revision")
    if not isinstance(name, str) or not isinstance(path, str):
        raise TypeError("prompt source name and path must be strings")
    if workspace is not None and not isinstance(workspace, str):
        raise TypeError("prompt source workspace must be str or None")
    if source_id is not None and not isinstance(source_id, str):
        raise TypeError("prompt source id must be str or None")
    if revision is not None and type(revision) is not int:
        raise TypeError("prompt source revision must be int or None")
    return PromptSource(
        name=name,
        path=path,
        workspace=workspace,
        id=source_id,
        revision=revision,
    )


async def load_files(paths: Sequence[str]) -> PromptSet:
    """Read explicit UTF-8 Markdown files; no frontmatter or templates are
    interpreted."""
    if isinstance(paths, (str, bytes)) or not isinstance(paths, Sequence) or not paths:
        raise TypeError("load_files(paths) requires a non-empty sequence of paths")
    if len(paths) > 32 or any(
        not isinstance(path, str) or not path.strip() for path in paths
    ):
        raise ValueError("load_files accepts 1 to 32 non-empty paths")
    result = _as_dict(
        await _host()("prompts.load_files", {"paths": list(paths)}),
        "prompts.load_files",
    )
    raw_sources = result["sources"]
    if not isinstance(raw_sources, list):
        raise TypeError("prompts.load_files sources must be a list")
    sources = tuple(_prompt_source(item) for item in raw_sources)
    system = result["system"]
    if not isinstance(system, str):
        raise TypeError("prompts.load_files system must be str")
    return PromptSet(system, sources=sources)


class Prompts:
    PromptSet = PromptSet
    PromptSource = PromptSource
    CompactionPolicy = CompactionPolicy
    compose = staticmethod(compose)
    load_files = staticmethod(load_files)


def setup(api: PythonApi) -> Awaitable[dict[str, object]]:
    _STATE.host = api.host
    return _resolved({"prompts": Prompts()})
