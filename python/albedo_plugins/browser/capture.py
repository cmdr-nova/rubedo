"""Bounded frame capture and reference construction. Page owns retention and
lifetime."""

from dataclasses import dataclass

from albedo_plugins.browser.errors import ProtocolError
from albedo_plugins.browser.observation import (
    AXNode,
    Node,
    attributes_from_snapshot,
    ax_properties,
    walk_ax,
)
from albedo_plugins.browser.transport import JSON, CDPSession


@dataclass
class FrameSession:
    cdp: CDPSession
    target_id: str
    root_frame: str = ""
    generation: int = 0
    ready: bool = False
    error: str | None = None


@dataclass(frozen=True)
class Reference:
    session_id: str
    frame_id: str
    generation: int
    backend_id: int
    role: str
    name: str
    attributes: dict[str, str]


@dataclass(frozen=True)
class CaptureLimits:
    snapshot_id: str
    max_nodes: int
    max_text: int
    max_depth: int


@dataclass
class CapturedFrames:
    rows: list[Node]
    references: dict[str, Reference]
    warnings: list[JSON]


_AX_PROP_KEYS = (
    "disabled",
    "checked",
    "selected",
    "expanded",
    "required",
    "readonly",
    "focused",
    "level",
)


async def _fetch_frame_ax(
    frame: JSON,
    state: FrameSession,
    dom_by_session: dict[str, dict[int, dict[str, str]]],
    limits: CaptureLimits,
    warnings: list[JSON],
) -> list[AXNode] | None:
    sid = frame["session_id"]
    try:
        if sid not in dom_by_session:
            snapshot = await state.cdp.send(
                "DOMSnapshot.captureSnapshot",
                {"computedStyles": []},
            )
            dom_by_session[sid] = attributes_from_snapshot(
                {
                    "strings": snapshot.get("strings", []),
                    "documents": snapshot.get("documents", []),
                }
            )
        return (
            await state.cdp.send(
                "Accessibility.getFullAXTree",
                {
                    "frameId": frame["id"],
                    "depth": limits.max_depth,
                },
            )
        )["nodes"]
    except ProtocolError as exc:
        warnings.append(
            {
                "kind": "frame_unavailable",
                "frame_id": frame["id"],
                "error": exc.to_dict(),
            }
        )
        return None


def _build_ax_row(
    ax: AXNode,
    *,
    frame_id: str,
    row_id: str,
    parent_row_id: str | None,
    depth: int,
    attributes: dict[int, dict[str, str]],
    limits: CaptureLimits,
    warnings: list[JSON],
) -> tuple[Node, Reference | None]:
    role = str(ax.get("role", {}).get("value", ""))
    name = str(ax.get("name", {}).get("value", ""))
    backend = ax.get("backendDOMNodeId")
    attrs = attributes.get(backend, {}) if isinstance(backend, int) else {}
    actionable = bool(
        backend
        and backend in attributes
        and role not in {"StaticText", "RootWebArea", "InlineTextBox"}
    )
    ref_id = row_id if actionable else None
    row: Node = {
        "id": row_id,
        "ref": ref_id,
        "role": "text" if role == "StaticText" else role,
        "name": name[: limits.max_text],
        "frame_id": frame_id,
        "parent": parent_row_id,
        "depth": depth,
    }
    if len(name) > limits.max_text:
        row["name_truncated"] = True
        warnings.append({"kind": "text_truncated", "node": row_id})
    props = ax_properties(ax)
    for key in _AX_PROP_KEYS:
        if key in props:
            row[key] = props[key]
    if attrs:
        row["attributes"] = dict(attrs)
        if "href" in attrs:
            row["href"] = attrs["href"]
    if "value" in ax:
        value = ax["value"].get("value")
        row["value"] = "[redacted]" if attrs.get("type") == "password" else value
        if isinstance(row["value"], str) and len(row["value"]) > limits.max_text:
            row["value"] = row["value"][: limits.max_text]
            warnings.append({"kind": "value_truncated", "node": row_id})
    reference: Reference | None = None
    if ref_id and isinstance(backend, int):
        reference = Reference("", frame_id, 0, backend, role, name, dict(attrs))
    return row, reference


async def capture_frames(
    frames: list[JSON],
    sessions: dict[str, FrameSession],
    limits: CaptureLimits,
) -> CapturedFrames:
    warnings: list[JSON] = []
    dom_by_session: dict[str, dict[int, dict[str, str]]] = {}
    refs: dict[str, Reference] = {}
    rows: list[Node] = []
    for frame in frames:
        if len(rows) >= limits.max_nodes:
            warnings.append(
                {"kind": "frame_omitted_by_node_limit", "frame_id": frame["id"]}
            )
            continue
        sid = frame["session_id"]
        state = sessions[sid]
        generation = state.generation
        raw = await _fetch_frame_ax(frame, state, dom_by_session, limits, warnings)
        if raw is None:
            continue
        attributes = dom_by_session[sid]
        nodes = walk_ax(raw)
        raw_ids = {n["nodeId"] for n in raw}
        if any(c not in raw_ids for n in raw for c in n.get("childIds", [])):
            warnings.append({"kind": "depth_or_tree_omission", "frame_id": frame["id"]})
        ids: dict[str, str] = {}
        for ax, parent, depth in nodes:
            if len(rows) >= limits.max_nodes:
                warnings.append({"kind": "node_limit", "frame_id": frame["id"]})
                break
            row_id = f"{limits.snapshot_id}:{len(rows) + 1}"
            ids[ax["nodeId"]] = row_id
            row, template = _build_ax_row(
                ax,
                frame_id=frame["id"],
                row_id=row_id,
                parent_row_id=ids.get(parent),
                depth=depth,
                attributes=attributes,
                limits=limits,
                warnings=warnings,
            )
            if template is not None:
                refs[row_id] = Reference(
                    sid,
                    template.frame_id,
                    generation,
                    template.backend_id,
                    template.role,
                    template.name,
                    template.attributes,
                )
            rows.append(row)
        if state.generation != generation:
            warnings.append(
                {"kind": "document_changed_during_capture", "frame_id": frame["id"]}
            )
    return CapturedFrames(rows, refs, warnings)
