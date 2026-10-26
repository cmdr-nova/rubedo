"""Brings the kernel's environment up to date with its workspace's .envrc
before each `run()`, as direnv's shell hook does before each prompt
(robot-docs/direnv.md). The person chooses per folder whether it loads; the
daemon keeps that choice and answers `direnv.state`. Jobs inherit os.environ,
so a loaded environment reaches every program the kernel starts after it.

`direnv export json` answers only what changed since the last call (the
DIRENV_* variables it leaves in the environment say what it loaded), so an
unchanged .envrc costs a few milliseconds, and an edited one reloads itself."""

from __future__ import annotations

import json
import os
import re
import subprocess
from collections.abc import Callable
from pathlib import Path

from albedo_api import PythonApi
import albedo_trace

# seconds a first evaluation may take: a `use flake` .envrc builds a dev shell
TIMEOUT = 600
COLOUR = re.compile(r"\x1b\[[0-9;]*m")
BLOCKED = re.compile(r"direnv: error (.*) is blocked\..*")

host_now: Callable[[str, dict[str, object]], object] | None = None
# the workspace, from the daemon's first answer; "" when nothing can load
# here (a remote workspace, or no direnv)
_directory: str | None = None
# whether this kernel applied an environment it may have to take back
_loaded = False


def setup(api: PythonApi) -> dict[str, object]:
    global host_now
    host_now = api.host_now
    return {}


def refresh() -> None:
    """Load, reload, or unload the workspace's .envrc in os.environ, printing
    what direnv says when something changed. Never raises: a job started
    without the environment beats no job."""
    global _directory, _loaded
    if host_now is None or _directory == "":
        return
    # one question per kernel for a folder that has no .envrc
    if _directory is not None and not _loaded and not _has_envrc(Path(_directory)):
        return
    try:
        state = host_now("direnv.state", {})
    except Exception:
        return
    if not isinstance(state, dict):
        return
    directory, direnv = state.get("directory"), state.get("direnv")
    if not isinstance(directory, str) or not isinstance(direnv, str):
        _directory = ""
        return
    _directory = directory
    if state.get("load") is True:
        _loaded = True
        _export(direnv, directory)
    elif _loaded:
        # from a folder no .envrc covers, direnv takes back what it loaded
        _loaded = False
        _export(direnv, "/")


def _has_envrc(directory: Path) -> bool:
    return any(
        (folder / ".envrc").is_file() for folder in (directory, *directory.parents)
    )


def _export(direnv: str, directory: str) -> None:
    try:
        with albedo_trace.unobserved():
            done = subprocess.run(
                [direnv, "export", "json"],
                cwd=directory,
                env=dict(os.environ),
                capture_output=True,
                text=True,
                timeout=TIMEOUT,
            )
    except subprocess.TimeoutExpired:
        print(
            f"direnv: gave up loading .envrc for {directory} after {TIMEOUT} s; jobs start without it"
        )
        return
    except OSError as error:
        print(f"direnv: could not run {direnv}: {error}")
        return
    try:
        change = json.loads(done.stdout) if done.stdout.strip() else {}
    except json.JSONDecodeError:
        change = {}
    for name, value in change.items() if isinstance(change, dict) else ():
        if value is None:
            os.environ.pop(name, None)
        elif isinstance(value, str):
            os.environ[name] = value
    for line in COLOUR.sub("", done.stderr).splitlines():
        blocked = BLOCKED.fullmatch(line.strip())
        if blocked:
            line = (
                f"direnv: {blocked[1]} changed since it was allowed, so jobs start "
                "without it until the person loads it again (/direnv)"
            )
        if line.strip():
            print(line)
