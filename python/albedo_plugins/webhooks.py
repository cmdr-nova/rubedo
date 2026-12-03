from __future__ import annotations

import builtins
from typing import TypedDict, cast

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


class _SecretReply(TypedDict):
    hook: dict[str, object]
    secret: str


host: Host


class Webhooks:
    async def list(self) -> builtins.list[Hook]:
        """Hooks targeting this session; a sender posts to `intake_url`. Agent
        management requires human opt-in."""
        return [
            Hook(item)
            for item in cast(
                builtins.list[dict[str, object]], await host("webhooks.list", {})
            )
        ]

    async def delivery(self, id: str) -> Record:
        """Read one accepted payload for this session, even without management permission."""
        return Record(
            cast(dict[str, object], await host("webhooks.delivery", {"id": id}))
        )

    async def create(self, name: str, secret: str | None = None) -> Record:
        """Create a signed endpoint; returns a generated secret when omitted."""
        value = cast(
            _SecretReply,
            await host("webhooks.create", {"name": name, "secret": secret}),
        )
        return Record({"hook": Hook(value["hook"]), "secret": value["secret"]})

    async def rotate(
        self, id: str, *, revision: int, secret: str | None = None
    ) -> Record:
        value = cast(
            _SecretReply,
            await host(
                "webhooks.rotate", {"id": id, "revision": revision, "secret": secret}
            ),
        )
        return Record({"hook": Hook(value["hook"]), "secret": value["secret"]})

    async def configure(
        self, id: str, *, revision: int, header: str, prefix: str = "sha256="
    ) -> Hook:
        return Hook(
            cast(
                dict[str, object],
                await host(
                    "webhooks.configure",
                    {
                        "id": id,
                        "revision": revision,
                        "header": header,
                        "prefix": prefix,
                    },
                ),
            )
        )

    async def enable(self, id: str, *, revision: int) -> Hook:
        return Hook(
            cast(
                dict[str, object],
                await host("webhooks.enable", {"id": id, "revision": revision}),
            )
        )

    async def disable(self, id: str, *, revision: int) -> Hook:
        return Hook(
            cast(
                dict[str, object],
                await host("webhooks.disable", {"id": id, "revision": revision}),
            )
        )

    async def delete(self, id: str, *, revision: int) -> Hook:
        return Hook(
            cast(
                dict[str, object],
                await host("webhooks.delete", {"id": id, "revision": revision}),
            )
        )


class WebhookError(HostError):
    pass


def setup(api: PythonApi) -> dict[str, object]:
    global host
    host = scoped_host(api.host, WebhookError)
    return {"webhooks": Webhooks(), "WebhookError": WebhookError}
