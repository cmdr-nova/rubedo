import builtins
from dataclasses import dataclass

from albedo_api import Host, HostError, PythonApi, Record, scoped_host


class WorkItem(Record):
    """One ledger item: item.id and item["id"] both work."""

    id: int
    title: str
    notes: str
    status: str
    parent: int | None
    session: str | None
    run: str | None
    revision: int
    workspace: str  # where it was filed: this workspace or a linked one


@dataclass
class _State:
    host: Host | None = None


_STATE = _State()


def _host() -> Host:
    if _STATE.host is None:
        raise RuntimeError("work plugin not initialized")
    return _STATE.host


async def _host_dict(method: str, args: dict[str, object]) -> dict[str, object]:
    reply = await _host()(method, args)
    if not isinstance(reply, dict):
        raise TypeError(f"expected dict from {method}, got {type(reply).__name__}")
    return reply


class Work:
    async def list(self, after: int = 0, limit: int = 50) -> builtins.list[WorkItem]:
        raw = await _host()("work.list", {"after": after, "limit": limit})
        if not isinstance(raw, list):
            raise TypeError(f"expected list from work.list, got {type(raw).__name__}")
        items: builtins.list[WorkItem] = []
        for item in raw:
            if not isinstance(item, dict):
                raise TypeError("malformed work.list entry")
            items.append(WorkItem(item))
        return items

    async def get(self, id: int) -> WorkItem:
        return WorkItem(await _host_dict("work.get", {"id": id}))

    async def create(
        self, title: str, notes: str = "", parent: int | None = None
    ) -> WorkItem:
        return WorkItem(
            await _host_dict(
                "work.create", {"title": title, "notes": notes, "parent": parent}
            )
        )

    async def update(self, id: int, *, revision: int, **changes: object) -> WorkItem:
        allowed = {"title", "notes", "status", "session", "run"}
        if unknown := changes.keys() - allowed:
            raise ValueError("unknown work fields: " + repr(unknown))
        return WorkItem(
            await _host_dict("work.update", {"id": id, "revision": revision, **changes})
        )

    async def delete(self, id: int, *, revision: int) -> WorkItem:
        """Remove an item at the revision you last read; one with sub-items stays."""
        return WorkItem(
            await _host_dict("work.delete", {"id": id, "revision": revision})
        )


class WorkError(HostError):
    pass


def setup(api: PythonApi) -> dict[str, object]:
    _STATE.host = scoped_host(api.host, WorkError)
    return {"work": Work(), "WorkError": WorkError}
