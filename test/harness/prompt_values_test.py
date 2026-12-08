"""Prompt composition and plugin exports do not need a daemon or provider."""

import asyncio
import json
import subprocess
import sys
import textwrap
from dataclasses import FrozenInstanceError
from pathlib import Path
from types import SimpleNamespace
from typing import cast
from unittest.mock import patch

import pytest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "python"))
sys.path.insert(0, str(ROOT / "test"))
from hypothesis import given, settings  # noqa: E402
from hypothesis import strategies as st  # noqa: E402

import hypothesis_profiles  # noqa: E402
from albedo_api import PythonApi  # noqa: E402
from albedo_plugins import personas as persona_module  # noqa: E402
from albedo_plugins import prompts as prompt_module  # noqa: E402


@settings(max_examples=hypothesis_profiles.cases(100))
@given(
    st.lists(
        st.text(alphabet=st.characters(blacklist_categories=("Cs",)), max_size=40),
        min_size=1,
        max_size=6,
    )
)
def test_composition_keeps_text_order_and_inputs_but_marks_sources_derived(
    suffixes: list[str],
) -> None:
    pieces = [" \nkeep: " + suffix + "\t" for suffix in suffixes]
    source = prompt_module.PromptSource(
        "Reviewer", "/reviewer.md", "/workspace", "reviewer", 3
    )
    values = [
        prompt_module.PromptSet(system=text, sources=(source,)) for text in pieces
    ]
    original = [value.encode() for value in values]
    combined = prompt_module.compose(*values)
    assert combined.system == "\n\n".join(pieces)
    assert [value.encode() for value in values] == original
    encoded_metadata = json.dumps(
        combined.metadata(), ensure_ascii=False, separators=(",", ":")
    )
    assert "keep:" not in encoded_metadata
    assert all(item.id is None and item.revision is None for item in combined.sources)
    with pytest.raises(FrozenInstanceError):
        setattr(combined, "system", "changed")  # noqa: B010


@settings(max_examples=hypothesis_profiles.cases(40))
@given(st.text(alphabet=st.characters(blacklist_categories=("Cs",)), max_size=30))
def test_compaction_conflicts_do_not_choose_or_mutate_a_policy(suffix: str) -> None:
    first = prompt_module.PromptSet(
        compaction=prompt_module.CompactionPolicy("augment", "keep " + suffix)
    )
    second = prompt_module.PromptSet(
        compaction=prompt_module.CompactionPolicy(
            "replace_system", "summarize " + suffix
        )
    )
    before = first.encode(), second.encode()
    encoded_metadata = json.dumps(
        first.metadata(), ensure_ascii=False, separators=(",", ":")
    )
    assert "keep " + suffix not in encoded_metadata
    with pytest.raises(ValueError):
        prompt_module.compose(first, second)
    assert (first.encode(), second.encode()) == before
    with pytest.raises(FrozenInstanceError):
        setattr(first.compaction, "instructions", "changed")  # noqa: B010


@settings(max_examples=hypothesis_profiles.cases(12))
@given(st.sampled_from(["x", "é", "\n", "\u0000", "\\", '"']), st.integers(-2, 2))
def test_encoded_budget_counts_escaped_text_and_the_value_envelope(
    character: str, adjustment: int
) -> None:
    limit = 1_048_576
    empty = {"system": "body", "compaction": None, "sources": []}

    def json_bytes(value: object) -> bytes:
        return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode(
            "utf-8"
        )

    overhead = len(json_bytes(empty))
    width = len(json_bytes(character)) - 2
    text = "body" + character * ((limit - overhead) // width + adjustment)
    encoded = json_bytes({**empty, "system": text})
    if len(encoded) > limit:
        with pytest.raises(ValueError):
            prompt_module.PromptSet(system=text)
    else:
        assert prompt_module.PromptSet(system=text).system == text


@settings(max_examples=hypothesis_profiles.cases(40))
@given(st.integers(min_value=1800, max_value=4095))
def test_metadata_budget_rejects_oversized_sources_with_short_system(size: int) -> None:
    source = prompt_module.PromptSource("source", "/" + "p" * size)
    with pytest.raises(ValueError):
        prompt_module.PromptSet(system="short", sources=(source,) * 5)


@settings(max_examples=hypothesis_profiles.cases(40))
@given(
    st.integers(min_value=0, max_value=32),
    st.integers(min_value=1, max_value=128),
)
def test_metadata_budget_accepts_bounded_source_sets(count: int, size: int) -> None:
    source = prompt_module.PromptSource("source", "/" + "p" * size)
    value = prompt_module.PromptSet(system="short", sources=(source,) * count)
    encoded = json.dumps(
        value.metadata(), ensure_ascii=False, separators=(",", ":")
    ).encode("utf-8")
    assert len(encoded) <= prompt_module.PROMPT_METADATA_LIMIT
    assert value.system == "short"


def test_plugin_exports_and_named_load_produce_the_same_prompt_unit() -> None:
    calls: list[tuple[str, dict[str, object]]] = []
    expected_text = "  Keep exact text.\n"
    expected = prompt_module.PromptSet(system=expected_text)

    async def host(method: str, arguments: dict[str, object]) -> object:
        calls.append((method, arguments))
        return expected.encode()

    async def journey() -> None:
        api = cast("PythonApi", SimpleNamespace(host=host))
        prompt_exports = await prompt_module.setup(api)
        persona_exports = await persona_module.setup(api)
        facade = cast("prompt_module.Prompts", prompt_exports["prompts"])
        library = cast("persona_module.Personas", persona_exports["personas"])
        loaded = await library.load("reviewer")
        assert isinstance(loaded, prompt_module.PromptSet)
        assert loaded == expected
        assert facade.compose(loaded, "extra").system == expected_text + "\n\nextra"
        assert facade.PromptSet is prompt_module.PromptSet

    with (
        patch.object(prompt_module._STATE, "host", host),
        patch.object(persona_module._STATE, "host", host),
    ):
        asyncio.run(journey())
    assert calls == [("personas.load", {"id": "reviewer"})]


def test_compose_rejects_oversized_repetition_before_joining() -> None:
    if sys.platform != "linux":
        pytest.skip("the memory oracle uses Linux address-space accounting")
    try:
        import resource
    except ImportError:
        pytest.skip("resource limits are unavailable")
    if not hasattr(resource, "RLIMIT_AS"):
        pytest.skip("RLIMIT_AS is unavailable")

    worker = textwrap.dedent(
        """
        import resource
        import sys
        sys.path.insert(0, sys.argv[1] + "/python")
        from albedo_plugins.prompts import PromptSet, compose

        limit = 128 * 1024 * 1024
        soft, hard = resource.getrlimit(resource.RLIMIT_AS)
        if soft != resource.RLIM_INFINITY:
            limit = min(limit, soft)
        if hard != resource.RLIM_INFINITY:
            limit = min(limit, hard)
        resource.setrlimit(resource.RLIMIT_AS, (limit, hard))
        prompt = PromptSet(system="x" * (256 * 1024))
        try:
            compose(*([prompt] * 512))
        except ValueError:
            print("value-error")
        except MemoryError:
            print("memory-error")
        else:
            print("returned")
        """
    )
    result = subprocess.run(  # noqa: S603
        [sys.executable, "-c", worker, str(ROOT)],
        cwd=ROOT,
        capture_output=True,
        text=True,
        timeout=20,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "value-error", result.stderr
