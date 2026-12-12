"""Install the command wrappers selected for a kernel's run() jobs.

Each wrapper lives under $ALBEDO_HOME/shims in its own directory. Write
scripts on the kernel's machine because only Python files travel to remote
kernels. See robot-docs/shims.md.
"""

import os
from collections.abc import Sequence
from dataclasses import dataclass
from pathlib import Path
lazy import shutil
lazy import tempfile


@dataclass(frozen=True)
class Shim:
    """Wrap name when needs is on the job's PATH, after trying fallbacks."""

    needs: str
    name: str
    script: str
    fallbacks: tuple[str, ...] = ()
    env: tuple[tuple[str, str], ...] = ()


# Older kernels prepended these directories without recording their owners.
# Even a session with no wrappers must strip them from an inherited PATH.
_LEGACY = frozenset({"nix", "mbx"})
_written: set[Path] = set()


def _with_fallbacks(entries: list[str], shims: Sequence[Shim]) -> str:
    """Append the first profile providing a missing tool, preserving user PATH."""
    path = os.pathsep.join(entries)
    for shim in shims:
        if not shim.fallbacks or shutil.which(shim.needs, path=path):
            continue
        for directory in (Path(d).expanduser() for d in shim.fallbacks):
            if os.access(directory / shim.needs, os.X_OK):
                path = os.pathsep.join([path, str(directory)])
                break
    return path


def _directory(wrapper: Shim) -> Path:
    """The directory of one wrapper, written once per kernel."""
    home = os.environ.get("ALBEDO_HOME") or str(Path("~/.albedo").expanduser())
    directory = Path(home, "shims", wrapper.needs)
    if directory not in _written:
        name, script = wrapper.name, wrapper.script
        directory.mkdir(parents=True, exist_ok=True)
        shim = directory / name
        if not shim.is_file() or shim.read_text() != script:
            temporary: Path | None = None
            try:
                with tempfile.NamedTemporaryFile(
                    mode="w",
                    encoding="utf-8",
                    prefix=f".{name}.",
                    dir=directory,
                    delete=False,
                ) as file:
                    temporary = Path(file.name)
                    file.write(script)
                    os.fchmod(file.fileno(), 0o755)
                temporary.replace(shim)
            finally:
                if temporary is not None:
                    temporary.unlink(missing_ok=True)
        _written.add(directory)
    return directory


def prepend(
    environment: dict[str, str] | None, shims: Sequence[Shim]
) -> dict[str, str] | None:
    """Resolve each tool on the job's unwrapped PATH before installing any shim."""
    base = environment or os.environ
    original = base.get("PATH", "")
    owned = _LEGACY.union(shim.needs for shim in shims)
    entries = [
        entry
        for entry in original.split(os.pathsep)
        if not (Path(entry).name in owned and Path(entry).parent.name == "shims")
    ]
    path = _with_fallbacks(entries, shims)
    active = [shim for shim in shims if shutil.which(shim.needs, path=path)]
    if not active and path == original:
        return environment
    directories = [str(_directory(shim)) for shim in active]
    extra = {key: value for shim in active for key, value in shim.env}
    return {**base, **extra, "PATH": os.pathsep.join([*directories, path])}
