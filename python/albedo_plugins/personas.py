"""Read-only access to the selected workspace persona catalog."""

import builtins
from collections.abc import Awaitable
from typing import Any, cast

from albedo_api import Host, PythonApi, Record
from albedo_api import resolved as _resolved
from albedo_prompt_values import CompactionPolicy, PromptSet, PromptSource, normalize

host: Host


class Personas:
    async def list(self, *, workspace: str | None = None) -> builtins.list[Record]:
        """List bounded metadata for personas visible in a workspace (default
        caller)."""
        arguments: dict[str, object] = (
            {} if workspace is None else {"workspace": workspace}
        )
        return [
            Record(item)
            for item in cast(
                "list[dict[str, object]]", await host("personas.list", arguments)
            )
        ]

    async def load(self, id: str, *, workspace: str | None = None) -> PromptSet:
        """Resolve one persona now as a PromptSet with descriptive provenance only."""
        if not isinstance(id, str) or not id.strip():
            raise TypeError("persona id must be a non-empty str")
        arguments: dict[str, object] = {"id": id.strip()}
        if workspace is not None:
            arguments["workspace"] = workspace
        prompts = cast("dict[str, object]", await host("personas.load", arguments))
        sources = tuple(
            PromptSource(**cast("dict[str, Any]", item))
            for item in cast("list[object]", prompts.get("sources", []))
        )
        return normalize(
            PromptSet(
                system=cast("str | None", prompts.get("system")),
                compaction=(
                    CompactionPolicy(**cast("dict[str, Any]", prompts["compaction"]))
                    if prompts.get("compaction")
                    else None
                ),
                sources=sources,
            )
        )


personas = Personas()


def setup(api: PythonApi) -> Awaitable[dict[str, object]]:
    global host
    host = api.host
    return _resolved({"personas": personas})
