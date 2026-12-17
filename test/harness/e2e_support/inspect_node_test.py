"""Inspection discovery must handle old announcements without loading huge logs."""

from io import BytesIO
from pathlib import Path
from typing import Any, override
from unittest.mock import patch

import pytest
from hypothesis import given, settings
from hypothesis import strategies as st

import hypothesis_profiles
from scenario_support.inspect_support import inspection_node


class BoundedLog(BytesIO):
    @override
    def read(self, size: Any = -1) -> bytes:
        if not 0 <= size <= 65536:
            raise AssertionError(f"unbounded log read: {size}")
        return super().read(size)


@settings(max_examples=hypothesis_profiles.cases(100))
@given(st.integers(0, 150000), st.integers(0, 150000))
def test_newest_matching_node_across_block_boundaries(prefix: int, suffix: int) -> None:
    data = (
        b"inspect: node albedo_42@older\n"
        + b"x" * prefix
        + b"\ninspect: node albedo_42@newest\n"
        + b"inspect: node albedo_7@other\n"
        + b"x" * suffix
    )
    with patch.object(Path, "open", return_value=BoundedLog(data)):
        assert inspection_node(Path("home"), 42) == "albedo_42@newest"


def test_absent_node_is_refused() -> None:
    with (
        patch.object(Path, "open", return_value=BoundedLog(b"unrelated\n")),
        pytest.raises(ValueError),
    ):
        inspection_node(Path("home"), 42)
