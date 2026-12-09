"""Plain-data observation schemas, selection, and rendering. No browser I/O here."""

import json
from typing import NotRequired, Required, TypedDict, Unpack

from albedo_plugins.browser.errors import SelectionError


class NodeQuery(TypedDict, total=False, extra_items=object):
    role: str | None
    name: str | None
    text: str | None
    frame_id: str | None
    exact: bool


class _SnapshotNodes(TypedDict, total=False):
    backendNodeId: list[int]
    attributes: list[list[int]]


class _SnapshotDocument(TypedDict, total=False):
    nodes: _SnapshotNodes


class _DOMSnapshot(TypedDict, total=False):
    strings: list[str]
    documents: list[_SnapshotDocument]


class _DescribedNode(TypedDict, total=False):
    attributes: list[str]


class _AXProperty(TypedDict):
    name: str
    value: NotRequired[dict[str, object]]


class AXNode(TypedDict, total=False):
    nodeId: Required[str]
    parentId: str
    childIds: list[str]
    ignored: bool
    role: dict[str, str]
    name: dict[str, str]
    value: dict[str, object]
    properties: list[_AXProperty]
    backendDOMNodeId: int


class Node(TypedDict):
    id: str
    ref: str | None
    role: str
    name: str
    frame_id: str
    parent: str | None
    depth: int
    value: NotRequired[object]
    href: NotRequired[str]
    # These properties preserve Chrome's AX values, including null.
    disabled: NotRequired[object]
    checked: NotRequired[object]
    selected: NotRequired[object]
    expanded: NotRequired[object]
    readonly: NotRequired[object]
    focused: NotRequired[object]
    required: NotRequired[object]
    level: NotRequired[object]
    attributes: NotRequired[dict[str, str]]
    name_truncated: NotRequired[bool]


class Observation(TypedDict):
    snapshot_id: str
    target_id: str
    url: str
    title: str
    captured_at: str
    capture_ms: float
    nodes: list[Node]
    frames: list[dict[str, object]]
    coverage: dict[str, object]


# Deliberately exclude value, style, inline handlers and arbitrary data attributes.
IDENTITY_ATTRIBUTES = (
    "id",
    "name",
    "type",
    "href",
    "role",
    "aria-label",
    "data-testid",
)


def attributes_from_snapshot(data: _DOMSnapshot) -> dict[int, dict[str, str]]:
    strings = data.get("strings", [])
    result: dict[int, dict[str, str]] = {}
    for document in data.get("documents", []):
        nodes = document.get("nodes", {})
        for backend_id, attrs in zip(
            nodes.get("backendNodeId", []), nodes.get("attributes", []), strict=False
        ):
            pairs = {
                strings[attrs[i]]: strings[attrs[i + 1]]
                for i in range(0, len(attrs), 2)
            }
            result[backend_id] = {
                k: pairs[k] for k in IDENTITY_ATTRIBUTES if k in pairs
            }
    return result


def attributes_from_node(node: _DescribedNode) -> dict[str, str]:
    flat = node.get("attributes", [])
    attrs = dict(zip(flat[::2], flat[1::2], strict=False))
    return {k: attrs[k] for k in IDENTITY_ATTRIBUTES if k in attrs}


def ax_properties(node: AXNode) -> dict[str, object]:
    return {
        p["name"]: p.get("value", {}).get("value") for p in node.get("properties", [])
    }


def _keep_ax_node(node: AXNode) -> bool:
    role = node.get("role", {}).get("value", "")
    name = node.get("name", {}).get("value", "")
    if node.get("ignored") or role == "InlineTextBox":
        return False
    return not (role in {"none", "generic", "LabelText"} and not name)


def _push_ax_children(
    stack: list[tuple[AXNode, str | None, int]],
    by_id: dict[str, AXNode],
    node: AXNode,
    parent_id: str | None,
    depth: int,
) -> None:
    for child in reversed(node.get("childIds", [])):
        if child in by_id:
            stack.append((by_id[child], parent_id, depth))


def walk_ax(
    nodes: list[AXNode],
) -> list[tuple[AXNode, str | None, int]]:
    """Reorder Chrome's breadth-first response into reading order, keeping context."""
    by_id = {n["nodeId"]: n for n in nodes}
    roots = [n for n in nodes if n.get("parentId") not in by_id]
    stack: list[tuple[AXNode, str | None, int]] = [
        (node, None, 0) for node in reversed(roots)
    ]
    seen: set[str] = set()
    result: list[tuple[AXNode, str | None, int]] = []
    while stack:
        node, parent, depth = stack.pop()
        key = node["nodeId"]
        if key in seen:
            continue
        seen.add(key)
        keep = _keep_ax_node(node)
        if keep:
            result.append((node, parent, depth))
        _push_ax_children(
            stack, by_id, node, key if keep else parent, depth + int(keep)
        )
    return result


def _matches_name(node_name: str, expected: str, *, exact: bool) -> bool:
    return node_name == expected if exact else expected in node_name


def _matches_text(node: Node, text: str) -> bool:
    return text in node["name"] or text in str(node.get("value", ""))


def _matches_node(
    node: Node,
    *,
    role: str | None,
    name: str | None,
    text: str | None,
    frame_id: str | None,
    exact: bool,
    fields: dict[str, object],
) -> bool:
    if role is not None and node["role"] != role:
        return False
    if frame_id is not None and node["frame_id"] != frame_id:
        return False
    if name is not None and not _matches_name(node["name"], name, exact=exact):
        return False
    if text is not None and not _matches_text(node, text):
        return False
    return all(node.get(k) == v for k, v in fields.items())


def find(
    observation: Observation,
    *,
    role: str | None = None,
    name: str | None = None,
    text: str | None = None,
    frame_id: str | None = None,
    exact: bool = True,
    **fields: object,
) -> list[Node]:
    """Pure selection. Exact names are case-sensitive; text is a substring filter."""
    return [
        node
        for node in observation["nodes"]
        if _matches_node(
            node,
            role=role,
            name=name,
            text=text,
            frame_id=frame_id,
            exact=exact,
            fields=fields,
        )
    ]


def one(observation: Observation, **query: Unpack[NodeQuery]) -> Node:
    """Require exactly one match; never choose the first ambiguous element."""
    matches = find(observation, **query)
    if len(matches) != 1:
        raise SelectionError(
            f"Expected one node, found {len(matches)}.",
            query=query,
            matches=[
                {
                    "ref": n["ref"],
                    "role": n["role"],
                    "name": n["name"],
                    "frame_id": n["frame_id"],
                }
                for n in matches[:10]
            ],
            observation_complete=observation["coverage"].get("complete", False),
        )
    return matches[0]


_RENDERED_NODE_ATTRS = (
    "value",
    "href",
    "disabled",
    "checked",
    "selected",
    "expanded",
    "required",
)


def _quote_json(value: object) -> str:
    return json.dumps(value, ensure_ascii=False)


def _render_node_line(node: Node, *, multi_frame: bool) -> str:
    label = f"[{node['ref']}]" if node["ref"] else "[-]"
    indent = "  " * min(node["depth"], 5)
    line = f"{indent}{label} {node['role']} {_quote_json(node['name'])}"
    for key in _RENDERED_NODE_ATTRS:
        if key in node:
            line += f" {key}={_quote_json(node[key])}"
    if node.get("name_truncated"):
        line += " [name truncated]"
    if multi_frame:
        line += f" frame={node['frame_id']}"
    return line


def render(observation: Observation, *, max_chars: int = 8000) -> str:
    """Bounded, escaped text view. The input observation is never changed."""
    if max_chars < 128:
        raise ValueError("max_chars must be at least 128")
    lines = [
        f"Snapshot {observation['snapshot_id']} | {_quote_json(observation['url'])}"
    ]
    if not observation["coverage"].get("complete"):
        lines.append(
            "COVERAGE INCOMPLETE: "
            + _quote_json(observation["coverage"].get("warnings", []))
        )
    by_id = {n["id"]: n for n in observation["nodes"]}
    multi_frame = len(observation["frames"]) > 1
    for node in observation["nodes"]:
        parent = by_id.get(node["parent"])
        if node["role"] == "text" and parent and parent["name"] == node["name"]:
            continue
        lines.append(_render_node_line(node, multi_frame=multi_frame))
    text = "\n".join(lines)
    if len(text) <= max_chars:
        return text
    suffix = "\n[RENDER TRUNCATED; structured observation is unchanged]"
    return text[: max_chars - len(suffix)] + suffix
