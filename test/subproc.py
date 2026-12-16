"""Shared subprocess helpers for test, verification, and benchmark scripts.

Resolving bare program names against PATH (honoring a custom ``env["PATH"]``)
fails loudly with ``FileNotFoundError`` when a tool is absent and keeps
non-production subprocess execution behind one audited boundary.
"""

import errno
import os
import shutil
import subprocess
from collections.abc import Mapping, Sequence
from typing import Any


def resolve(
    argv: Sequence[str | os.PathLike[str]],
    env: Mapping[str, str] | None = None,
) -> list[str]:
    """Return ``argv`` as strings with any bare program name resolved on PATH."""
    command = [os.fspath(part) for part in argv]
    if not command:
        raise ValueError("empty subprocess command")
    program = command[0]
    if "/" not in program and os.sep not in program:
        search = env.get("PATH") if env is not None else None
        resolved = shutil.which(program, path=search)
        if resolved is None:
            raise FileNotFoundError(errno.ENOENT, os.strerror(errno.ENOENT), program)
        command[0] = resolved
    return command


def run(
    argv: Sequence[str | os.PathLike[str]],
    *,
    check: bool = False,
    **kwargs: Any,
) -> subprocess.CompletedProcess[Any]:
    return subprocess.run(  # noqa: S603
        resolve(argv, kwargs.get("env")), check=check, **kwargs
    )


def check_output(
    argv: Sequence[str | os.PathLike[str]],
    **kwargs: Any,
) -> Any:
    return subprocess.check_output(  # noqa: S603
        resolve(argv, kwargs.get("env")), **kwargs
    )


def popen(
    argv: Sequence[str | os.PathLike[str]],
    **kwargs: Any,
) -> subprocess.Popen[Any]:
    return subprocess.Popen(  # noqa: S603
        resolve(argv, kwargs.get("env")), **kwargs
    )
