"""Move a session between harness-owned daemons for prompt-value history scenarios."""

import json
import urllib.parse
import urllib.request
from typing import Any

from harness import operation_id, wait_until


def transfer_session(source: Any, target: Any, session: str) -> None:
    def raw(daemon: Any, method: str, path: str, body: bytes | None = None) -> bytes:
        request = urllib.request.Request(
            daemon.base + path,
            data=body,
            method=method,
            headers={
                "Authorization": "Bearer " + daemon.connection["token"],
                "Content-Type": "application/octet-stream"
                if "/segments/" in path
                else "application/json",
            },
        )
        with urllib.request.urlopen(request, timeout=60) as response:
            return response.read()

    transfer = operation_id()
    manifest = raw(
        source,
        "POST",
        f"/transfers/{transfer}/export",
        json.dumps({"session_id": session}).encode(),
    )
    workspace = urllib.parse.urlencode({"workspace": str(target.root)})
    raw(target, "PUT", f"/transfers/{transfer}/import?{workspace}", manifest)
    for index, segment in enumerate(json.loads(manifest)["segments"]):
        offset = 0
        while offset < segment["bytes"]:
            path = f"/transfers/{transfer}/export/segments/{index}?offset={offset}"
            chunk = raw(source, "GET", path)
            raw(
                target,
                "PUT",
                f"/transfers/{transfer}/import/segments/{index}?offset={offset}",
                chunk,
            )
            offset += len(chunk)
    ready = json.loads(raw(target, "POST", f"/transfers/{transfer}/import/ready"))
    if ready["state"] != "ready":
        raise AssertionError(ready)
    raw(target, "POST", f"/transfers/{transfer}/import/activate")
    wait_until(
        lambda: (
            json.loads(raw(target, "GET", f"/transfers/{transfer}/import"))["state"]
            == "active"
        ),
        120,
        "prompt-value transfer did not activate",
    )
