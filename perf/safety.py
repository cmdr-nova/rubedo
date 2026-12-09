"""Refuse output containing provided secrets or recognizable credential formats."""

import base64
import html
import json
import os
import re
import tempfile
from collections.abc import Iterable
from pathlib import Path
from typing import Any
from urllib.parse import unquote

SECRET_NAME = re.compile(
    r"token|secret|password|api.?key|credential|authorization", re.I
)
KEY_PATTERNS = (
    re.compile(r"sk-(?:proj-|or-v1-)?[A-Za-z0-9_-]{20,}"),
    re.compile(r"gh[pousr]_[A-Za-z0-9]{20,}"),
    re.compile(r"github_pat_[A-Za-z0-9_]{20,}"),
    re.compile(r"(?:AKIA|ASIA)[0-9A-Z]{16}"),
    re.compile(r"eyJ[A-Za-z0-9_-]{15,}\.[A-Za-z0-9_-]{15,}\.[A-Za-z0-9_-]{10,}"),
    re.compile(r"-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----"),
)


class SecretScanner:
    def __init__(self, extra: Iterable[str] = ()) -> None:
        self.values = {
            value
            for key, value in os.environ.items()
            if SECRET_NAME.search(key) and len(value) >= 8
        }
        self.values.update(value for value in extra if value and len(value) >= 8)

    def _check_text(self, text: str, label: str) -> None:
        for candidate in (text, html.unescape(text), unquote(text)):
            if any(value in candidate for value in self.values):
                raise ValueError(
                    f"secret scan rejected {label}: provided credential value"
                )
            if any(pattern.search(candidate) for pattern in KEY_PATTERNS):
                raise ValueError(
                    f"secret scan rejected {label}: credential-shaped string"
                )

    @staticmethod
    def _sse_fragments(text: str) -> list[str]:
        fragments: list[str] = []
        for line in text.splitlines():
            if not (line.startswith("data: ") and line != "data: [DONE]"):
                continue
            event = json.loads(line[6:])
            for choice in event.get("choices", []):
                delta = choice.get("delta", {})
                fragments.extend(
                    v
                    for v in (
                        delta.get("content"),
                        delta.get("reasoning_content"),
                    )
                    if isinstance(v, str)
                )
                for tool in delta.get("tool_calls", []):
                    fragments.append(tool.get("function", {}).get("arguments", ""))
        return fragments

    def _check_string(self, value: str, label: str) -> None:
        self._check_text(value, label)
        # Credentials may span SSE deltas. Scan reconstructed model text
        # and tool arguments as well as each original response byte.
        fragments = self._sse_fragments(value)
        if fragments:
            self._check_text("".join(fragments), label)

    def _walk(self, value: Any, label: str) -> None:
        if isinstance(value, dict):
            if "body" in value and "status" in value:
                body = base64.b64decode(value["body"]).decode()
                self._walk(body, label)
            for item in value.values():
                self._walk(item, label)
        elif isinstance(value, list):
            for item in value:
                self._walk(item, label)
        elif isinstance(value, bytes):
            self._walk(value.decode("utf-8", errors="replace"), label)
        elif isinstance(value, str):
            self._check_string(value, label)

    def check(self, content: Any, *, label: str = "output") -> None:
        self._walk(content, label)

    def write_json(self, path: str | Path, data: Any) -> None:
        path = Path(path)
        self.check(data, label=str(path))
        text = json.dumps(data, indent=2) + "\n"
        self.check(text, label=str(path))
        path.parent.mkdir(parents=True, exist_ok=True)
        descriptor, temporary = tempfile.mkstemp(prefix=".perf-", dir=path.parent)
        try:
            with os.fdopen(descriptor, "w") as handle:
                handle.write(text)
            Path(temporary).replace(path)
        finally:
            Path(temporary).unlink(missing_ok=True)
