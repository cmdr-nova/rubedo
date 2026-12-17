import builtins
from dataclasses import dataclass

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


@dataclass
class _State:
    host: Host | None = None


_STATE = _State()


def _host() -> Host:
    if _STATE.host is None:
        raise RuntimeError("paperclips plugin not initialized")
    return _STATE.host


def _vent(value: object, method: str) -> Vent:
    if not isinstance(value, dict):
        raise TypeError(f"expected dict from {method}, got {type(value).__name__}")
    return Vent(value)


class Paperclips:
    async def vent(
        self, topic: str, message: str, suggestion: str = "", title: str = ""
    ) -> Vent:
        """Record one complaint for the user to review in /paperclips."""
        value = await _host()(
            "paperclips.vent",
            {
                "topic": topic,
                "message": message,
                "suggestion": suggestion,
                "title": title,
            },
        )
        return _vent(value, "paperclips.vent")

    async def list(self, limit: int = 20) -> builtins.list[Vent]:
        """Recent vents from every session, newest first."""
        value = await _host()("paperclips.list", {"limit": limit})
        if not isinstance(value, list):
            raise TypeError(
                f"expected list from paperclips.list, got {type(value).__name__}"
            )
        return [_vent(item, "paperclips.list") for item in value]

    async def resolve(self, id: int, note: str) -> Vent:
        """Close an open or acknowledged vent your change fixed."""
        value = await _host()("paperclips.resolve", {"id": id, "note": note})
        return _vent(value, "paperclips.resolve")


def setup(api: PythonApi) -> dict[str, object]:
    _STATE.host = api.host
    return {"paperclips": Paperclips()}
