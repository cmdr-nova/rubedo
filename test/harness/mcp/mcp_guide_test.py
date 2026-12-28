"""Rubedo keeps the MCP Events, channels, resources and skills texts out of every
prompt and serves them from `mcp.guide(topic)` instead
(albedo_plugins/mcp.py GUIDES). A defect lets a guide drift from the
daemon's own text (albedo_ext_mcp/extension.gleam *_instructions), drops a
topic, or answers an unknown topic with something other than a clear error.
"""

import json
import re
from pathlib import Path

import pytest

from albedo_plugins import mcp

ROOT = Path(__file__).resolve().parents[3]
GLEAM = ROOT / "extensions/mcp/src/albedo_ext_mcp/extension.gleam"


def gleam_const(name: str) -> str:
    source = GLEAM.read_text()
    match = re.search(rf'pub const {name} =\n  "((?:[^"\\]|\\.)*)"', source)
    assert match, f"{name} not found in {GLEAM}"
    return json.loads(f'"{match.group(1)}"')


@pytest.mark.parametrize(
    ("topic", "const"),
    [
        ("events", "event_instructions"),
        ("channels", "channel_instructions"),
        ("resources", "resource_instructions"),
        ("skills", "skill_instructions"),
    ],
)
def test_each_guide_is_the_daemons_text_word_for_word(topic: str, const: str) -> None:
    assert mcp.GUIDES[topic] == gleam_const(const)


def test_the_prompt_pointer_names_every_topic() -> None:
    pointer = gleam_const("guide_instructions")
    for topic in mcp.GUIDES:
        assert f"mcp.guide('{topic}')" in pointer


def test_guide_lists_topics_and_refuses_an_unknown_one() -> None:
    binding = mcp.Mcp.__new__(mcp.Mcp)
    assert (
        binding.guide()
        == "mcp.guide(topic) topics: events, channels, resources, skills"
    )
    assert binding.guide("events") == mcp.GUIDES["events"]
    with pytest.raises(ValueError, match="no MCP guide named 'nope'"):
        binding.guide("nope")
