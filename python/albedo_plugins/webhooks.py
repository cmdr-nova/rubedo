import builtins
from dataclasses import dataclass

from albedo_api import Host, HostError, PythonApi, Record, scoped_host


class Hook(Record):
    id: str
    session: str
    name: str
    enabled: bool
    url: str
    intake_url: str | None
    signature_header: str
    signature_prefix: str
    revision: int


@dataclass
class _State:
    host: Host | None = None


_STATE = _State()


def _host() -> Host:
    if _STATE.host is None:
        raise RuntimeError("webhooks plugin not initialized")
    return _STATE.host


async def _host_dict(method: str, args: dict[str, object]) -> dict[str, object]:
    reply = await _host()(method, args)
    if not isinstance(reply, dict):
        raise TypeError(f"expected dict from {method}, got {type(reply).__name__}")
    return reply


async def _secret_reply(method: str, args: dict[str, object]) -> Record:
    value = await _host_dict(method, args)
    hook = value["hook"]
    secret = value["secret"]
    if not isinstance(hook, dict) or not isinstance(secret, str):
        raise TypeError(f"malformed {method} reply")
    return Record({"hook": Hook(hook), "secret": secret})


class Webhooks:
    async def list(self) -> builtins.list[Hook]:
        """Hooks targeting this session; a sender posts to `intake_url`. Agent
        management requires human opt-in."""
        raw = await _host()("webhooks.list", {})
        if not isinstance(raw, list):
            raise TypeError(
                f"expected list from webhooks.list, got {type(raw).__name__}"
            )
        hooks: builtins.list[Hook] = []
        for item in raw:
            if not isinstance(item, dict):
                raise TypeError("malformed webhooks.list entry")
            hooks.append(Hook(item))
        return hooks

    async def delivery(self, id: str) -> Record:
        """Read one accepted payload for this session, even without management
        permission."""
        return Record(await _host_dict("webhooks.delivery", {"id": id}))

    async def create(self, name: str, secret: str | None = None) -> Record:
        """Create a signed endpoint; returns a generated secret when omitted."""
        return await _secret_reply("webhooks.create", {"name": name, "secret": secret})

    async def rotate(
        self, id: str, *, revision: int, secret: str | None = None
    ) -> Record:
        return await _secret_reply(
            "webhooks.rotate", {"id": id, "revision": revision, "secret": secret}
        )

    async def configure(
        self, id: str, *, revision: int, header: str, prefix: str = "sha256="
    ) -> Hook:
        return Hook(
            await _host_dict(
                "webhooks.configure",
                {
                    "id": id,
                    "revision": revision,
                    "header": header,
                    "prefix": prefix,
                },
            )
        )

    async def enable(self, id: str, *, revision: int) -> Hook:
        return Hook(
            await _host_dict("webhooks.enable", {"id": id, "revision": revision})
        )

    async def disable(self, id: str, *, revision: int) -> Hook:
        return Hook(
            await _host_dict("webhooks.disable", {"id": id, "revision": revision})
        )

    async def delete(self, id: str, *, revision: int) -> Hook:
        return Hook(
            await _host_dict("webhooks.delete", {"id": id, "revision": revision})
        )


class WebhookError(HostError):
    pass


def setup(api: PythonApi) -> dict[str, object]:
    _STATE.host = scoped_host(api.host, WebhookError)
    return {"webhooks": Webhooks(), "WebhookError": WebhookError}
