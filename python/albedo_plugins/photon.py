from __future__ import annotations

from typing import cast

from albedo_api import Host, HostError, PythonApi, scoped_host

host: Host


class Photon:
    async def send(self, text: str, *, key: str | None = None) -> str:
        """Send an iMessage to the paired chat without an incoming message reference.

        Pass a stable key to make retries idempotent: repeating the same key
        and text returns the stored message GUID without sending again.
        """
        args: dict[str, object] = {"text": text}
        if key is not None:
            args["key"] = key
        return cast(str, await host("photon.send", args))

    async def reply(self, message_ref: str, text: str, thread: bool = False) -> str:
        """Reply to an incoming iMessage in the paired chat; return the sent GUID.

        thread=True shows the reply under the message it answers.
        """
        return cast(
            str,
            await host(
                "photon.reply", {"guid": message_ref, "text": text, "thread": thread}
            ),
        )

    async def react(self, message_ref: str, emoji: str) -> str:
        """Add a Tapback to a paired incoming message and return its GUID."""
        return cast(
            str, await host("photon.react", {"guid": message_ref, "emoji": emoji})
        )


class PhotonError(HostError):
    pass


def setup(api: PythonApi) -> dict[str, object]:
    global host
    host = scoped_host(api.host, PhotonError)
    return {"photon": Photon(), "PhotonError": PhotonError}
