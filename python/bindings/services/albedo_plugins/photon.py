from dataclasses import dataclass

from albedo_api import Host, HostError, PythonApi, scoped_host


@dataclass
class _State:
    host: Host | None = None


_STATE = _State()


def _host() -> Host:
    if _STATE.host is None:
        raise RuntimeError("photon plugin not initialized")
    return _STATE.host


async def _call_str(method: str, args: dict[str, object]) -> str:
    reply = await _host()(method, args)
    if not isinstance(reply, str):
        raise TypeError(f"expected str from {method}, got {type(reply).__name__}")
    return reply


class Photon:
    async def send(self, text: str, *, key: str | None = None) -> str:
        """Send an iMessage to the paired chat without an incoming message reference.

        Pass a stable key to make retries idempotent: repeating the same key
        and text returns the stored message GUID without sending again.
        """
        args: dict[str, object] = {"text": text}
        if key is not None:
            args["key"] = key
        return await _call_str("photon.send", args)

    async def reply(self, message_ref: str, text: str, *, thread: bool = False) -> str:
        """Reply to an incoming iMessage in the paired chat; return the sent GUID.

        thread=True shows the reply under the message it answers.
        """
        return await _call_str(
            "photon.reply", {"guid": message_ref, "text": text, "thread": thread}
        )

    async def react(self, message_ref: str, emoji: str) -> str:
        """Add a Tapback to a paired incoming message and return its GUID."""
        return await _call_str("photon.react", {"guid": message_ref, "emoji": emoji})


class PhotonError(HostError):
    pass


def setup(api: PythonApi) -> dict[str, object]:
    _STATE.host = scoped_host(api.host, PhotonError)
    return {"photon": Photon(), "PhotonError": PhotonError}
