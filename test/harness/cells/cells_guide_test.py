"""Rubedo keeps the python tool's longer docs out of every prompt and serves
them from `cells.guide(topic)` instead (albedo_cell_tools.py GUIDES). A defect
lets a guide drift from the daemon's own text (albedo/kernel/commands/python_tool.gleam
*_guide), drops a topic the prompt names, or answers an unknown topic with
something other than a clear error.
"""

import json
import re
from pathlib import Path

import pytest

import albedo_cell_tools

ROOT = Path(__file__).resolve().parents[3]
GLEAM = ROOT / "apps/albedo/src/albedo/kernel/commands/python_tool.gleam"


def gleam_const(name: str) -> str:
    match = re.search(rf'pub const {name} =\n  "((?:[^"\\]|\\.)*)"', GLEAM.read_text())
    assert match, f"{name} not found in {GLEAM}"
    return json.loads(f'"{match.group(1)}"')


@pytest.mark.parametrize("topic", ["cells", "media", "shell"])
def test_each_guide_is_the_daemons_text_word_for_word(topic: str) -> None:
    assert albedo_cell_tools.GUIDES[topic] == gleam_const(f"{topic}_guide")


def test_the_prompt_names_every_topic() -> None:
    instructions = gleam_const("instructions")
    assert "cells.guide(topic)" in instructions
    for topic in albedo_cell_tools.GUIDES:
        assert f"'{topic}'" in instructions


def test_guide_lists_topics_and_refuses_an_unknown_one() -> None:
    cells = albedo_cell_tools.Cells.__new__(albedo_cell_tools.Cells)
    assert cells.guide() == "cells.guide(topic) topics: cells, media, shell"
    assert cells.guide("media") == albedo_cell_tools.GUIDES["media"]
    with pytest.raises(ValueError, match="no cells guide named 'nope'"):
        cells.guide("nope")
