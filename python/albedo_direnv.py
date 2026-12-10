"""direnv for the model's jobs: before each `run()`, the kernel's environment
catches up with the .envrc direnv would load for the kernel's folder, as
direnv's shell hook does before each prompt (robot-docs/direnv.md). The kernel
is the shell: os.chdir into another project loads that one's .envrc, and
leaving it unloads it.

direnv decides what loads: a file the person allowed loads, a blocked or
denied one does not. `direnv export json` answers only what changed since the
last call (the DIRENV_* variables it leaves in the environment say what it
loaded), so an unchanged .envrc costs a few milliseconds and an edited one
reloads by itself. Jobs inherit os.environ, so every program the kernel starts
afterwards sees the same environment."""

import json
import os
import re
import subprocess
from dataclasses import dataclass
from pathlib import Path
lazy import shutil
lazy import tempfile

import albedo_trace

# seconds a first evaluation may take: a `use flake` .envrc builds a dev shell
TIMEOUT = 600
COLOUR = re.compile(r"\x1b\[[0-9;]*m")
BLOCKED = re.compile(r"direnv: error (.*) is blocked\..*")


@dataclass
class _State:
    # the direnv this kernel runs, found once; "" when there is none
    direnv: str | None = None
    # whether this kernel loaded an environment it may have to take back; one the
    # daemon inherited from the shell that started it stays alone
    loaded: bool = False


_STATE = _State()


def _decode_export(stdout: str) -> dict[str, object]:
    try:
        change: object = json.loads(stdout)
    except json.JSONDecodeError:
        return {}
    return change if isinstance(change, dict) else {}


def _unload_blocked_env(direnv: str) -> dict[str, object]:
    # A changed .envrc is blocked, but direnv's JSON still describes the
    # old environment. Ask direnv to leave it from a directory with no
    # .envrc before applying that stale export.
    try:
        with tempfile.TemporaryDirectory() as empty:
            unload = subprocess.run(  # noqa: S603  # vetted direnv export command
                [direnv, "export", "json"],
                cwd=empty,
                env=dict(os.environ),
                capture_output=True,
                text=True,
                timeout=TIMEOUT,
                check=False,
            )
    except OSError, subprocess.TimeoutExpired:
        return {}
    return _decode_export(unload.stdout)


def _apply_export(change: dict[str, object]) -> None:
    for name, value in change.items():
        if value is None:
            os.environ.pop(name, None)
        elif isinstance(value, str):
            os.environ[name] = value
    _STATE.loaded = "DIRENV_DIR" in os.environ


def _report_direnv_lines(lines: list[str]) -> None:
    for line in lines:
        match = BLOCKED.fullmatch(line.strip())
        if match:
            # the person allows it, not the model
            message = (
                f"direnv: {match[1]} is not allowed, so jobs start without it "
                "until the person allows it"
            )
        else:
            message = line
        if message.strip():
            print(message)


def refresh() -> None:
    """Load, reload or unload the .envrc for the kernel's folder, printing what
    direnv says when something changed. Never raises: a job started without
    the environment beats no job."""
    if _STATE.direnv is None:
        _STATE.direnv = shutil.which("direnv") or ""
    here = Path.cwd()
    # nothing to load here, and nothing loaded to take back
    if not _STATE.direnv or not (_STATE.loaded or _has_envrc(here)):
        return
    try:
        with albedo_trace.unobserved():
            done = subprocess.run(  # noqa: S603  # vetted direnv export command
                [_STATE.direnv, "export", "json"],
                cwd=here,
                env=dict(os.environ),
                capture_output=True,
                text=True,
                timeout=TIMEOUT,
                check=False,
            )
    except subprocess.TimeoutExpired:
        print(
            f"direnv: gave up loading .envrc for {here} after {TIMEOUT} s; "
            "jobs start without it"
        )
        return
    except OSError as error:
        print(f"direnv: could not run {_STATE.direnv}: {error}")
        return
    stderr = COLOUR.sub("", done.stderr)
    lines = stderr.splitlines()
    blocked = any(BLOCKED.fullmatch(line.strip()) for line in lines)
    change = (
        _unload_blocked_env(_STATE.direnv)
        if blocked and _STATE.loaded
        else _decode_export(done.stdout)
    )
    _apply_export(change)
    _report_direnv_lines(lines)


def _has_envrc(directory: Path) -> bool:
    return any(
        (folder / ".envrc").is_file() for folder in (directory, *directory.parents)
    )
