"""Keep the shipped kernel parseable on the version in pyrightconfig.json.

E2E uses the local interpreter, so Python 3.15 can hide syntax that breaks
remote boot on older hosts. Check every module, including disabled plugins.
"""

import ast
import json
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[3]


def supported() -> tuple[int, int]:
    config = json.loads((ROOT / "pyrightconfig.json").read_text(encoding="utf-8"))
    major, minor = config["pythonVersion"].split(".")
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
