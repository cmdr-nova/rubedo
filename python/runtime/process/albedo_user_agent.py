"""Default User-Agent header for HTTP fetches made by Python kernels."""

import functools
import importlib.abc
import sys
from collections.abc import Callable, Mapping, Sequence
from dataclasses import dataclass
from importlib.machinery import ModuleSpec
from types import ModuleType
from typing import override

USER_AGENT = "albedo/1.0 (+https://albedo.sh)"
_DEFAULT_URLLIB_PREFIX = "Python-urllib/"
_PATCHED_ATTR = "_albedo_user_agent_patched"


@dataclass
class _State:
    installed: bool = False


_STATE = _State()


def _replace_default_ua(opener: object) -> None:
    headers = getattr(opener, "addheaders", None)
    if not isinstance(headers, list):
        return
    headers[:] = [
        (
            name,
            USER_AGENT
            if name.lower() == "user-agent" and value.startswith(_DEFAULT_URLLIB_PREFIX)
            else value,
        )
        for name, value in headers
    ]


def _has_user_agent(headers: Mapping[object, object]) -> bool:
    return any(
        (isinstance(name, str) and name.lower() == "user-agent")
        or (isinstance(name, bytes) and name.lower() == b"user-agent")
        for name in headers
    )


def _patch_urllib(module: ModuleType) -> None:
    opener_cls = getattr(module, "OpenerDirector", None)
    if opener_cls is None:
        return
    original_init = getattr(opener_cls, "__init__", None)
    if original_init is not None and not getattr(original_init, _PATCHED_ATTR, False):

        @functools.wraps(original_init)
        def init(self: object, *args: object, **kwargs: object) -> None:
            original_init(self, *args, **kwargs)
            _replace_default_ua(self)

        setattr(init, _PATCHED_ATTR, True)
        opener_cls.__init__ = init

    if (existing := getattr(module, "_opener", None)) is not None:
        _replace_default_ua(existing)


def _patch_http_client(module: ModuleType) -> None:
    conn_cls = getattr(module, "HTTPConnection", None)
    if conn_cls is None:
        return
    original_request = getattr(conn_cls, "request", None)
    if original_request is None or getattr(original_request, _PATCHED_ATTR, False):
        return

    @functools.wraps(original_request)
    def request(
        self: object,
        method: str,
        url: str,
        body: object = None,
        headers: Mapping[object, object] | None = None,
        *,
        encode_chunked: bool = False,
    ) -> None:
        if headers is None:
            effective: Mapping[object, object] = {"User-Agent": USER_AGENT}
        elif not _has_user_agent(headers):
            effective = {**headers, "User-Agent": USER_AGENT}
        else:
            effective = headers
        original_request(
            self, method, url, body, effective, encode_chunked=encode_chunked
        )

    setattr(request, _PATCHED_ATTR, True)
    conn_cls.request = request


_PATCHERS: dict[str, Callable[[ModuleType], None]] = {
    "urllib.request": _patch_urllib,
    "http.client": _patch_http_client,
}


class _PostImportLoader(importlib.abc.Loader):
    def __init__(
        self,
        loader: importlib.abc.Loader,
        patch: Callable[[ModuleType], None],
    ) -> None:
        self._loader = loader
        self._patch = patch

    @override
    def create_module(self, spec: ModuleSpec) -> ModuleType | None:
        return self._loader.create_module(spec)

    @override
    def exec_module(self, module: ModuleType) -> None:
        try:
            self._loader.exec_module(module)
        finally:
            if "__loader__" in module.__dict__:
                module.__dict__["__loader__"] = self._loader
            if module.__spec__ is not None:
                module.__spec__.loader = self._loader
        self._patch(module)

    def __getattr__(self, name: str) -> object:
        return getattr(self._loader, name)


class _Finder(importlib.abc.MetaPathFinder):
    @override
    def find_spec(
        self,
        fullname: str,
        path: Sequence[str] | None,
        target: ModuleType | None = None,
    ) -> ModuleSpec | None:
        patch = _PATCHERS.get(fullname)
        if patch is None:
            return None
        try:
            start = sys.meta_path.index(self) + 1
        except ValueError:
            return None
        for finder in sys.meta_path[start:]:
            spec = finder.find_spec(fullname, path, target)
            if spec is not None:
                if spec.loader is not None and not isinstance(
                    spec.loader, _PostImportLoader
                ):
                    spec.loader = _PostImportLoader(spec.loader, patch)
                return spec
        return None


def install() -> None:
    """Apply USER_AGENT to stdlib HTTP clients lazily on import."""
    if _STATE.installed:
        return
    _STATE.installed = True
    sys.meta_path.insert(0, _Finder())
    for name, patch in _PATCHERS.items():
        if (module := sys.modules.get(name)) is not None:
            patch(module)
