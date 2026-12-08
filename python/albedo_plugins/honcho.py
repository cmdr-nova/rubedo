"""Query the human peer bound to this session's Honcho enrollment."""

from albedo_api import Host, HostError, PythonApi, scoped_host


class Honcho:
    def __init__(self, host: Host) -> None:
        self._host = host

    async def ask(self, question: str) -> str:
        """Ask about remembered preferences or previous conversations."""
        reply = await self._host("honcho.ask", {"question": question})
        if not isinstance(reply, str):
            raise TypeError(f"expected str from honcho.ask, got {type(reply).__name__}")
        return reply

    async def status(self) -> dict[str, object]:
        """This session's enrollment, pending deliveries, and pause reason."""
        reply = await self._host("honcho.status", {})
        if not isinstance(reply, dict):
            raise TypeError(
                f"expected dict from honcho.status, got {type(reply).__name__}"
            )
        return reply


class HonchoError(HostError):
    pass


def setup(api: PythonApi) -> dict[str, object]:
    return {
        "honcho": Honcho(scoped_host(api.host, HonchoError)),
        "HonchoError": HonchoError,
    }
