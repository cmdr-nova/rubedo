"""Session helpers for the upload scenario."""

import json
from typing import Any

from harness import Albedo


def contents(item: dict[str, Any]) -> str:
    content = item.get("content", "")
    if isinstance(content, str):
        return content
    return " ".join(part.get("text", "") for part in content if isinstance(part, dict))


def change(app: Albedo, session: str, fields: dict[str, Any]) -> Any:
    with app.api(f"/sessions/{session}/configuration") as response:
        response.read()
        etag = response.headers["ETag"]
    if "workspace" in fields:
        fields = {**fields, "family_revision": app.family_revision(session)}
    with app.api(
        f"/sessions/{session}/configuration",
        fields,
        method="PATCH",
        headers={"If-Match": etag},
    ) as response:
        return json.load(response)
