"""Prompt composition and plugin exports do not need a daemon or provider."""

import asyncio
import json
import subprocess
import sys
import textwrap
import unittest
from dataclasses import FrozenInstanceError
from pathlib import Path
from types import SimpleNamespace
from typing import cast
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "python"))
sys.path.insert(0, str(ROOT / "test"))
from hypothesis import given, settings  # noqa: E402
from hypothesis import strategies as st  # noqa: E402

import hypothesis_profiles  # noqa: E402
from albedo_api import PythonApi  # noqa: E402
from albedo_plugins import personas as persona_module  # noqa: E402
from albedo_plugins import prompts as prompt_module  # noqa: E402


class PromptValueTests(unittest.TestCase):
    @settings(max_examples=hypothesis_profiles.cases(100))
    @given(
        st.lists(
            st.text(alphabet=st.characters(blacklist_categories=("Cs",)), max_size=40),
            min_size=1,
            max_size=6,
        )
    )
    def test_composition_keeps_text_order_and_inputs_but_marks_sources_derived(
        self, suffixes: list[str]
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
        self.assertEqual(combined.system, "\n\n".join(pieces))
        self.assertEqual([value.encode() for value in values], original)
        encoded_metadata = json.dumps(
            combined.metadata(), ensure_ascii=False, separators=(",", ":")
        )
        self.assertNotIn("keep:", encoded_metadata)
        self.assertTrue(
            all(item.id is None and item.revision is None for item in combined.sources)
        )
        with self.assertRaises(FrozenInstanceError):
            setattr(combined, "system", "changed")  # noqa: B010

    @settings(max_examples=hypothesis_profiles.cases(40))
    @given(st.text(alphabet=st.characters(blacklist_categories=("Cs",)), max_size=30))
    def test_compaction_conflicts_do_not_choose_or_mutate_a_policy(
        self, suffix: str
    ) -> None:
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
        self.assertNotIn("keep " + suffix, encoded_metadata)
        with self.assertRaises(ValueError):
            prompt_module.compose(first, second)
        self.assertEqual((first.encode(), second.encode()), before)
        with self.assertRaises(FrozenInstanceError):
            setattr(first.compaction, "instructions", "changed")  # noqa: B010

    @settings(max_examples=hypothesis_profiles.cases(12))
    @given(st.sampled_from(["x", "é", "\n", "\u0000", "\\", '"']), st.integers(-2, 2))
    def test_encoded_budget_counts_escaped_text_and_the_value_envelope(
        self, character: str, adjustment: int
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
            with self.assertRaises(ValueError):
                prompt_module.PromptSet(system=text)
        else:
            self.assertEqual(prompt_module.PromptSet(system=text).system, text)

    @settings(max_examples=hypothesis_profiles.cases(40))
    @given(st.integers(min_value=1800, max_value=4095))
    def test_metadata_budget_rejects_oversized_sources_with_short_system(
        self, size: int
    ) -> None:
        source = prompt_module.PromptSource("source", "/" + "p" * size)
        with self.assertRaises(ValueError):
            prompt_module.PromptSet(system="short", sources=(source,) * 5)

    @settings(max_examples=hypothesis_profiles.cases(40))
    @given(
        st.integers(min_value=0, max_value=32),
        st.integers(min_value=1, max_value=128),
    )
    def test_metadata_budget_accepts_bounded_source_sets(
        self, count: int, size: int
    ) -> None:
        source = prompt_module.PromptSource("source", "/" + "p" * size)
        value = prompt_module.PromptSet(system="short", sources=(source,) * count)
        encoded = json.dumps(
            value.metadata(), ensure_ascii=False, separators=(",", ":")
        ).encode("utf-8")
        self.assertLessEqual(len(encoded), prompt_module.PROMPT_METADATA_LIMIT)
        self.assertEqual(value.system, "short")

    def test_plugin_exports_and_named_load_produce_the_same_prompt_unit(self) -> None:
        self.calls = []
        expected_text = "  Keep exact text.\n"
        expected = prompt_module.PromptSet(system=expected_text)

        async def host(method: str, arguments: dict[str, object]) -> object:
            self.calls.append((method, arguments))
            return expected.encode()

        async def journey() -> None:
            api = cast("PythonApi", SimpleNamespace(host=host))
            prompt_exports = await prompt_module.setup(api)
            persona_exports = await persona_module.setup(api)
            facade = cast("prompt_module.Prompts", prompt_exports["prompts"])
            library = cast("persona_module.Personas", persona_exports["personas"])
            loaded = await library.load("reviewer")
            self.assertIsInstance(loaded, prompt_module.PromptSet)
            self.assertEqual(loaded, expected)
            self.assertEqual(
                facade.compose(loaded, "extra").system, expected_text + "\n\nextra"
            )
            self.assertIs(facade.PromptSet, prompt_module.PromptSet)

        with (
            patch.object(prompt_module, "host", host, create=True),
            patch.object(persona_module, "host", host, create=True),
        ):
            asyncio.run(journey())
        self.assertEqual(self.calls, [("personas.load", {"id": "reviewer"})])

    def test_compose_rejects_oversized_repetition_before_joining(self) -> None:
        if sys.platform != "linux":
            self.skipTest("the memory oracle uses Linux address-space accounting")
        try:
            import resource
        except ImportError:
            self.skipTest("resource limits are unavailable")
        if not hasattr(resource, "RLIMIT_AS"):
            self.skipTest("RLIMIT_AS is unavailable")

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
        result = subprocess.run(
            [sys.executable, "-c", worker, str(ROOT)],
            cwd=ROOT,
            capture_output=True,
            text=True,
            timeout=20,
            check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "value-error", result.stderr)
