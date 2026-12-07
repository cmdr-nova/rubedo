"""Explicit reusable prompt values; they are resolved before agent creation."""

from collections.abc import Awaitable, Sequence
from typing import Any, cast

from albedo_api import Host, PythonApi
from albedo_api import resolved as _resolved
from albedo_prompt_values import PROMPT_METADATA_LIMIT as PROMPT_METADATA_LIMIT
from albedo_prompt_values import CompactionPolicy, PromptSet, PromptSource, compose
from albedo_prompt_values import normalize as normalize

host: Host


async def load_files(paths: Sequence[str]) -> PromptSet:
    """Read explicit UTF-8 Markdown files; no frontmatter or templates are
    interpreted."""
    if isinstance(paths, (str, bytes)) or not isinstance(paths, Sequence) or not paths:
        raise TypeError("load_files(paths) requires a non-empty sequence of paths")
    if len(paths) > 32 or any(
        not isinstance(path, str) or not path.strip() for path in paths
    ):
        raise ValueError("load_files accepts 1 to 32 non-empty paths")
    result = cast(
        "dict[str, object]", await host("prompts.load_files", {"paths": list(paths)})
    )
    sources = tuple(
        PromptSource(**cast("dict[str, Any]", item))
        for item in cast("list[object]", result["sources"])
    )
    return PromptSet(cast("str", result["system"]), sources=sources)


class Prompts:
    PromptSet = PromptSet
    PromptSource = PromptSource
    CompactionPolicy = CompactionPolicy
    compose = staticmethod(compose)
    load_files = staticmethod(load_files)


def setup(api: PythonApi) -> Awaitable[dict[str, object]]:
    global host
    host = api.host
    return _resolved({"prompts": Prompts()})
