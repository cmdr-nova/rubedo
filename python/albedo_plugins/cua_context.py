"""Settings, media callback and errors shared by the CUA driver and Spaces."""

from collections.abc import Callable
from dataclasses import dataclass

from albedo_api import HostError, HostNow


@dataclass
class _State:
    attach_media: Callable[[bytes], str] | None = None
    settings_call: HostNow | None = None


STATE = _State()


class CuaError(RuntimeError):
    """A cua-driver operation failed; `code` and `details` carry structured
    refusal facts."""

    def __init__(
        self,
        message: str,
        *,
        code: str = "cua_error",
        **details: object,
    ) -> None:
        super().__init__(message)
        self.code = code
        self.details = details

    def to_dict(self) -> dict[str, object]:
        return {"code": self.code, "message": str(self), **self.details}


def settings_section() -> dict[str, object]:
    """The `cua` settings the host reads from extensions.json (`cua.settings`)."""
    if STATE.settings_call is None:
        return {}
    try:
        raw = STATE.settings_call("cua.settings", {})
    except HostError as error:
        raise CuaError(str(error), code="invalid_settings") from error
    if not isinstance(raw, dict):
        raise CuaError("cua settings must be an object", code="invalid_settings")
    return raw
