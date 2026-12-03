"""Worktree handles shared by the worktrees and agents bindings."""

from __future__ import annotations

from dataclasses import dataclass
from typing import cast

from albedo_api import Host, HostError

host: Host | None = None


class WorktreeError(HostError):
    pass


@dataclass(frozen=True)
class Worktree:
    """A handle to a version-control worktree under ~/.albedo/wt."""

    id: str
    name: str
    path: str
    workspace: str
    repo: str
    origin: str
    kind: str
    revision: str | None = None
    branch: str | None = None
    session: str | None = None
    exists: bool = True

    async def remove(self, *, force: bool = False) -> bool:
        """Remove this worktree from version control and delete its directory."""
        if host is None:
            raise WorktreeError("unavailable", "worktrees extension is unavailable")
        return bool(await host("worktrees.remove", {"target": self.id, "force": force}))


def decode(raw: dict[str, object]) -> Worktree:
    return Worktree(
        id=str(raw["id"]),
        name=str(raw["name"]),
        path=str(raw["path"]),
        workspace=str(raw.get("workspace") or raw["path"]),
        repo=str(raw["repo"]),
        origin=str(raw.get("origin") or raw["repo"]),
        kind=str(raw["kind"]),
        revision=cast("str | None", raw.get("revision")),
        branch=cast("str | None", raw.get("branch")),
        session=cast("str | None", raw.get("session")),
        exists=bool(raw.get("exists", True)),
    )
