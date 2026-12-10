"""Detached kernel identities retained beside their sockets."""

import json
import os
import stat
from pathlib import Path
lazy import tempfile

import albedo_proc

NAME = "identity.json"
SOCKET = "kernel.sock"
GROUP_FIELDS = ("pid", "pgid", "leader")


def write(run_dir: str, groups: dict[str, dict[str, object]] | None = None) -> None:
    """Publish this kernel's identity without storing its attach token."""
    directory = Path(run_dir).resolve()
    pid = os.getpid()
    identity = {
        "home": str(directory.parent.parent),
        "run_dir": str(directory),
        "cwd": str(Path.cwd()),
        "pid": pid,
        "pgid": os.getpgrp(),
        "leader": albedo_proc.leader_token(pid),
        "groups": {
            identity: {key: group[key] for key in GROUP_FIELDS if key in group}
            for identity, group in (groups or {}).items()
        },
    }
    fd, temporary = tempfile.mkstemp(dir=directory, prefix=".identity-")
    try:
        with os.fdopen(fd, "w") as target:
            json.dump(identity, target)
        Path(temporary).replace(directory / NAME)
    finally:
        Path(temporary).unlink(missing_ok=True)


def _verified_kernel_entry(
    identity: dict[str, object], directory: Path, root: Path
) -> dict[str, str] | None:
    pid = identity.get("pid")
    leader = identity.get("leader")
    cwd = identity.get("cwd")
    if not isinstance(pid, int) or pid <= 1 or identity.get("pgid") != pid:
        return None
    if not isinstance(leader, str) or not isinstance(cwd, str):
        return None
    if identity.get("home") != str(root) or identity.get("run_dir") != str(directory):
        return None
    if albedo_proc.leader_token(pid) != leader or os.getpgid(pid) != pid:
        return None
    os.kill(pid, 0)
    owned = json.dumps(
        {key: identity.get(key, {}) for key in (*GROUP_FIELDS, "groups")}
    )
    return {"run_dir": str(directory), "cwd": cwd, "owned": owned}


def _load_verified_kernel(directory: Path, root: Path) -> dict[str, str] | None:
    if not stat.S_ISSOCK((directory / SOCKET).stat().st_mode):
        return None
    with (directory / NAME).open() as source:
        identity = json.loads(source.read(1024 * 1024 + 1))
    if not isinstance(identity, dict):
        return None
    return _verified_kernel_entry(identity, directory, root)


def discover(home: str, known: list[str]) -> list[dict[str, str]]:
    """Return verified local kernels absent from the daemon's ownership records."""
    root = Path(home).resolve()
    runs = root / "run"
    found: list[dict[str, str]] = []
    excluded = {Path(path).resolve() for path in known}
    if not runs.is_dir():
        return found
    for directory in runs.iterdir():
        if directory.is_symlink() or directory in excluded or not directory.is_dir():
            continue
        try:
            entry = _load_verified_kernel(directory, root)
        except OSError, ValueError:
            continue
        if entry is not None:
            found.append(entry)
    return found
