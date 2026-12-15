"""Which processes belong to which session, and what they use.

The daemon records each session's kernel and the process groups of its run
jobs (`agents.resources`); this module reads the live process table and
attributes processes to them. It can only see the machine it runs on, so a
session whose workspace is on another host is left without processes.
"""

import asyncio
import ctypes
import json
import os
import struct
import subprocess
import sys
from collections.abc import Awaitable, Callable, Mapping, Sequence
from dataclasses import dataclass
from pathlib import Path

import albedo_memory
import albedo_proc

PS = "ps"
DARWIN_VNODE_PATH_INFO = 9
DARWIN_VNODE_PATH_INFO_SIZE = 2352
DARWIN_CWD_OFFSET = 152  # past the vnode_info that opens pvi_cdir


@dataclass(frozen=True)
class Row:
    pid: int
    ppid: int
    pgid: int
    rss_kib: int
    cpu: float
    etime: str
    name: str
    command: str


def _ps(*columns: str) -> list[str]:
    result = subprocess.run(  # noqa: S603 -- vetted ps argv list
        [PS, "-A", *(f"-o{column}=" for column in columns)],
        capture_output=True,
        text=True,
        timeout=5,
        check=True,
    )
    return result.stdout.splitlines()


def sample() -> list[Row]:
    """Every live, non-zombie process, as `ps` lists it (macOS and Linux)."""
    commands = {}
    for line in _ps("pid", "args"):
        pid, _, args = line.strip().partition(" ")
        if pid.isdigit():
            commands[int(pid)] = args.strip()
    rows = []
    for line in _ps("pid", "ppid", "pgid", "rss", "pcpu", "etime", "stat", "comm"):
        fields = line.split(None, 7)
        if len(fields) < 8 or fields[6].startswith("Z"):
            continue
        pid = int(fields[0])
        if pid not in commands:
            continue
        name = Path(fields[7].strip()).name or fields[7].strip()
        rows.append(
            Row(
                pid,
                int(fields[1]),
                int(fields[2]),
                int(fields[3]),
                float(fields[4]),
                fields[5],
                name,
                commands[pid],
            )
        )
    # The ps that sampled this is still in its own listing.
    me = os.getpid()
    return [row for row in rows if not (row.ppid == me and row.name == "ps")]


def elapsed(etime: str) -> int:
    """Seconds in ps's `[[dd-]hh:]mm:ss`."""
    days, _, clock = etime.rpartition("-")
    seconds = 0
    for part in clock.split(":"):
        seconds = seconds * 60 + int(part)
    return seconds + (int(days) * 86400 if days else 0)


def working_directory(pid: int) -> str | None:
    """A process's current directory, or None where it cannot be read."""
    if sys.platform == "darwin":
        try:
            libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
        except OSError:
            return None
        buffer = ctypes.create_string_buffer(DARWIN_VNODE_PATH_INFO_SIZE)
        if (
            libproc.proc_pidinfo(
                pid, DARWIN_VNODE_PATH_INFO, 0, buffer, DARWIN_VNODE_PATH_INFO_SIZE
            )
            <= 0
        ):
            return None
        path = struct.unpack_from("1024s", buffer.raw, DARWIN_CWD_OFFSET)[0]
        return path.split(b"\0", 1)[0].decode(errors="replace") or None
    try:
        return str(Path(f"/proc/{pid}/cwd").readlink())
    except OSError:
        return None


def locality(cwd: str) -> str:
    """The host a workspace lives on: `""` for this machine's paths, else the
    `user@host` of a remote `user@host:/path`."""
    return "" if cwd.startswith("/") or ":" not in cwd else cwd.split(":", 1)[0]


def _str(value: object) -> str:
    return value if isinstance(value, str) else ""


def _int(value: object) -> int:
    return value if isinstance(value, int) and not isinstance(value, bool) else 0


def _float(value: object) -> float:
    return (
        float(value)
        if isinstance(value, (int, float)) and not isinstance(value, bool)
        else 0.0
    )


def _jobs(
    owner: Mapping[str, object], own_jobs: dict[str, int]
) -> dict[str, dict[str, object]]:
    """The job groups a session's kernel reported, by job id. The calling
    kernel's own live jobs win: the daemon may not have heard of one yet."""
    kernel = owner.get("kernel")
    raw_groups = kernel.get("groups") if isinstance(kernel, Mapping) else None
    try:
        groups = (
            json.loads(raw_groups) if isinstance(raw_groups, str) and raw_groups else {}
        )
    except ValueError:
        groups = {}
    jobs: dict[str, dict[str, object]] = {
        job: group
        for job, group in groups.items()
        if isinstance(job, str)
        and isinstance(group, dict)
        and isinstance(group.get("pgid"), int)
    }
    for job, pgid in own_jobs.items():
        jobs[job] = {**jobs.get(job, {}), "pgid": pgid}
    return jobs


def _left_group(members: list[Row], groups: dict[int, int], pgid: int) -> bool:
    """Whether a member of the group has a parent in another one."""
    return any(groups.get(row.ppid, pgid) != pgid for row in members)


def _attribute_owner(
    owner: Mapping[str, object],
    rows: list[Row],
    own_jobs: dict[str, int],
    *,
    groups: dict[int, int],
    members_by_group: dict[int, list[Row]],
    owner_of: dict[int, tuple[str, str | None]],
) -> set[int]:
    excluded: set[int] = set()
    owner_id = _str(owner["id"])
    raw_kernel = owner.get("kernel")
    kernel = raw_kernel if isinstance(raw_kernel, Mapping) else {}
    for job, group in _jobs(owner, own_jobs).items():
        pgid = group["pgid"]
        if not isinstance(pgid, int):
            continue
        leader = group.get("leader")
        members = members_by_group.get(pgid, [])
        if _left_group(members, groups, pgid):
            excluded |= albedo_proc.adopted(
                albedo_proc.Group(pgid, leader if isinstance(leader, str) else None)
            )
        for row in members:
            owner_of.setdefault(row.pid, (owner_id, job))
    for row in rows:
        if row.pgid == kernel.get("pgid") or row.pid == kernel.get("pid"):
            owner_of.setdefault(row.pid, (owner_id, None))
    return excluded


def _propagate_descendants(
    owner_of: dict[int, tuple[str, str | None]],
    children: dict[int, list[Row]],
    excluded: set[int],
) -> None:
    queue = list(owner_of)
    while queue:
        pid = queue.pop()
        for child in children.get(pid, []):
            if child.pid not in owner_of and child.pid not in excluded:
                owner_of[child.pid] = owner_of[pid]
                queue.append(child.pid)


def attribute(
    owners: Sequence[Mapping[str, object]],
    rows: list[Row],
    own_id: str,
    own_jobs: dict[str, int],
) -> dict[str, list[dict[str, object]]]:
    """Each session's live processes by session id. A process is a session's
    when it is in the group of one of its jobs or its kernel, or descends from
    one that is. A process that a job's member left the group still parents
    (ssh's ControlPersist proxy) is nobody's."""
    own_locality = locality(
        next((_str(o["cwd"]) for o in owners if o["id"] == own_id), "")
    )
    owner_of: dict[int, tuple[str, str | None]] = {}
    by_session = {_str(owner["id"]): owner for owner in owners}
    excluded: set[int] = set()
    groups = {row.pid: row.pgid for row in rows}
    members_by_group: dict[int, list[Row]] = {}
    children: dict[int, list[Row]] = {}
    for row in rows:
        members_by_group.setdefault(row.pgid, []).append(row)
        children.setdefault(row.ppid, []).append(row)
    for owner in owners:
        if locality(_str(owner["cwd"])) != own_locality:
            continue
        excluded |= _attribute_owner(
            owner,
            rows,
            own_jobs if _str(owner["id"]) == own_id else {},
            groups=groups,
            members_by_group=members_by_group,
            owner_of=owner_of,
        )
    for pid in excluded:
        owner_of.pop(pid, None)
    _propagate_descendants(owner_of, children, excluded)
    found: dict[str, list[dict[str, object]]] = {}
    for row in rows:
        if row.pid in owner_of:
            session, job = owner_of[row.pid]
            found.setdefault(session, []).append(
                _process(row, session, job, _str(by_session[session]["cwd"]))
            )
    return found


def _process(
    row: Row, session: str, job: str | None, fallback_cwd: str
) -> dict[str, object]:
    rss = row.rss_kib * 1024
    memory = (
        albedo_memory.darwin_footprint(row.pid) if sys.platform == "darwin" else None
    )
    return {
        "pid": row.pid,
        "ppid": row.ppid,
        "pgid": row.pgid,
        "session": session,
        "job_id": job,
        "name": row.name,
        "command": row.command,
        "cwd": working_directory(row.pid)
        or (fallback_cwd if locality(fallback_cwd) == "" else ""),
        "cpu_percent": row.cpu,
        "rss_bytes": rss,
        "memory_bytes": memory or rss,
        "elapsed_seconds": elapsed(row.etime),
    }


def totals(processes: Sequence[Mapping[str, object]]) -> dict[str, float | int]:
    return {
        "process_count": len(processes),
        "cpu_percent": round(sum(_float(p["cpu_percent"]) for p in processes), 1),
        "memory_bytes": sum(_int(p["memory_bytes"]) for p in processes),
        "rss_bytes": sum(_int(p["rss_bytes"]) for p in processes),
    }


def session_record(
    owner: Mapping[str, object], processes: Sequence[Mapping[str, object]]
) -> dict[str, object]:
    total = totals(processes)
    return {
        "session": owner["id"],
        "name": owner["name"],
        "cwd": owner["cwd"],
        **total,
        "total": total,
        "processes": sorted(
            processes, key=lambda p: (_str(p["job_id"]), _int(p["pid"]))
        ),
    }


def _no_jobs() -> dict[str, int]:
    """The local job owner supplies groups when the run binding is active."""
    return {}


local_job_groups: Callable[[], Awaitable[dict[str, int]] | dict[str, int]] = _no_jobs


async def collect(
    owners: Sequence[Mapping[str, object]], own_id: str, own_jobs: dict[str, int]
) -> dict[str, list[dict[str, object]]]:
    rows = await asyncio.to_thread(sample)
    return attribute(owners, rows, own_id, own_jobs)
