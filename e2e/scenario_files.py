"""Where the end-to-end scenario files live.

Core and cross-extension composition scenarios live under ``e2e/scenarios/``.
A scenario that belongs to one shipped extension lives beside it, in
``extensions/<name>/e2e/``, and imports the shared harness from ``e2e/``.
Scenario basenames must be unique.
"""

from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CORE = ROOT / "e2e"
SCENARIOS = CORE / "scenarios"
EXTENSIONS = ROOT / "extensions"


def files() -> list[Path]:
    found = [*SCENARIOS.rglob("*_test.py"), *EXTENSIONS.glob("*/e2e/*_test.py")]
    names: dict[str, Path] = {}
    for path in found:
        other = names.setdefault(path.name, path)
        if other != path:
            message = f"two scenario files are named {path.name}: {other}, {path}"
            raise ValueError(message)
    return sorted(found, key=lambda path: path.name)


def find(name: str) -> Path | None:
    """The scenario file with this basename, wherever it lives."""
    return next((path for path in files() if path.name == name), None)


def is_scenario(path: str) -> bool:
    """Whether a repository-relative path names a scenario file's location."""
    parts = Path(path).parts
    if not path.endswith("_test.py"):
        return False
    return (
        parts[:2] == ("e2e", "scenarios")
        or (len(parts) == 2 and parts[0] == "e2e")
        or (len(parts) == 4 and parts[0] == "extensions" and parts[2] == "e2e")
    )


def extension_files(extension: str) -> list[Path]:
    """The scenarios beside one extension."""
    return sorted((EXTENSIONS / extension / "e2e").glob("*_test.py"))
