"""Keep shipped Python modules parseable on their supported versions.

E2E uses the local interpreter, so Python 3.15 can hide syntax that breaks
remote boot or PATH-launched helpers on older hosts. Check every bundled module,
including disabled plugins, and check ambient-python3 helpers against 3.12.
"""

import ast
import tomllib
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
AMBIENT_PYTHON_VERSION = (3, 12)
AMBIENT_PYTHON_HELPERS = (
    ROOT / "packages" / "albedo_file" / "priv" / "contained_read.py",
    ROOT / "python" / "mcp_stdio.py",
    ROOT / "scripts" / "api-reference.py",
)


def supported() -> tuple[int, int]:
    config = tomllib.loads((ROOT / "pyproject.toml").read_text(encoding="utf-8"))
    major, minor = config["tool"]["ty"]["environment"]["python-version"].split(".")
    return int(major), int(minor)


@pytest.mark.parametrize(
    "path",
    sorted((ROOT / "python").rglob("*.py")),
    ids=lambda path: str(path.relative_to(ROOT)),
)
def test_bundle_parses_on_supported_python(path: Path) -> None:
    ast.parse(
        path.read_text(encoding="utf-8"),
        filename=str(path),
        feature_version=supported(),
    )


@pytest.mark.parametrize(
    "path",
    AMBIENT_PYTHON_HELPERS,
    ids=lambda path: str(path.relative_to(ROOT)),
)
def test_ambient_helpers_parse_on_python_312(path: Path) -> None:
    ast.parse(
        path.read_text(encoding="utf-8"),
        filename=str(path),
        feature_version=AMBIENT_PYTHON_VERSION,
    )
