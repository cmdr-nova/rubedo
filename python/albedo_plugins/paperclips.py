from __future__ import annotations

import builtins
from typing import cast

from albedo_api import Host, PythonApi, Record


class Vent(Record):
    id: int
    title: str
    topic: str
    message: str
    suggestion: str
    reply: str
    status: str
    session: str | None
    cwd: str
    created_at: str
    resolution: str
    resolved_by: str | None


host: Host


class Paperclips:
    async def vent(
        self, topic: str, message: str, suggestion: str = "", title: str = ""
    ) -> Vent:
        """Record one complaint for the user to review in /paperclips."""
        value = await host(
            "paperclips.vent",
            {
                "topic": topic,
                "message": message,
                "suggestion": suggestion,
                "title": title,
            },
        )
        return Vent(cast(dict[str, object], value))

    async def list(self, limit: int = 20) -> builtins.list[Vent]:
        """Recent vents from every session, newest first."""
        value = await host("paperclips.list", {"limit": limit})
        return [Vent(item) for item in cast(builtins.list[dict[str, object]], value)]

    async def resolve(self, id: int, note: str) -> Vent:
        """Close an open or acknowledged vent your change fixed."""
        value = await host("paperclips.resolve", {"id": id, "note": note})
        return Vent(cast(dict[str, object], value))


def setup(api: PythonApi) -> dict[str, object]:
    global host
    host = api.host
    return {"paperclips": Paperclips()}
