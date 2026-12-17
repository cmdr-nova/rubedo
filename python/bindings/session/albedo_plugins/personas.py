"""Read-only access to the selected workspace persona catalog."""

import builtins
from collections.abc import Awaitable
from dataclasses import dataclass

from albedo_api import Host, PythonApi, Record
from albedo_api import resolved as _resolved
from albedo_prompt_values import CompactionPolicy, PromptSet, PromptSource, normalize


@dataclass
class _State:
    host: Host | None = None


_STATE = _State()


def _host() -> Host:
    if _STATE.host is None:
        raise RuntimeError("personas plugin not initialized")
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


def _compaction_policy(raw: object) -> CompactionPolicy:
    data = _as_dict(raw, "compaction policy")
    mode = data["mode"]
    instructions = data["instructions"]
    if not isinstance(mode, str) or not isinstance(instructions, str):
        raise TypeError("compaction mode and instructions must be strings")
    return CompactionPolicy(mode=mode, instructions=instructions)


class Personas:
    async def list(self, *, workspace: str | None = None) -> builtins.list[Record]:
        """List bounded metadata for personas visible in a workspace (default
        caller)."""
        arguments: dict[str, object] = (
            {} if workspace is None else {"workspace": workspace}
        )
        raw = await _host()("personas.list", arguments)
        if not isinstance(raw, list):
            raise TypeError(
                f"expected list from personas.list, got {type(raw).__name__}"
            )
        return [Record(_as_dict(item, "persona entry")) for item in raw]

    async def load(self, id: str, *, workspace: str | None = None) -> PromptSet:
        """Resolve one persona now as a PromptSet with descriptive provenance only."""
        if not isinstance(id, str) or not id.strip():
            raise TypeError("persona id must be a non-empty str")
        arguments: dict[str, object] = {"id": id.strip()}
        if workspace is not None:
            arguments["workspace"] = workspace
        prompts = _as_dict(await _host()("personas.load", arguments), "personas.load")
        raw_sources = prompts.get("sources", [])
        if not isinstance(raw_sources, list):
            raise TypeError("personas.load sources must be a list")
        sources = tuple(_prompt_source(item) for item in raw_sources)
        system = prompts.get("system")
        if system is not None and not isinstance(system, str):
            raise TypeError("personas.load system must be str or None")
        raw_compaction = prompts.get("compaction")
        compaction = _compaction_policy(raw_compaction) if raw_compaction else None
        return normalize(
            PromptSet(
                system=system,
                compaction=compaction,
                sources=sources,
            )
        )


personas = Personas()


def setup(api: PythonApi) -> Awaitable[dict[str, object]]:
    _STATE.host = api.host
    return _resolved({"personas": personas})
