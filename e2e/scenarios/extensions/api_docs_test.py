"""Every public call in the model's Python namespace is named in the text the
model is given. Agents otherwise discover the API with dir() and help(), or
miss parts of it entirely (files.write, cells.last_id, and bash's timeout were
all real but undocumented).

The session enables every installed extension but the compaction strategies,
so the namespace and the request are the daemon's own: no list of plugins or
of instruction sources is kept here. An MCP server is configured so the `mcp`
binding loads, and every shipped binding must have loaded."""

import ast
import json
import re
import sys
from typing import Any

from harness import ROOT, Albedo, Provider, Reply, cell_output, python, text

PLUGINS = ROOT / "python/albedo_plugins"
FAKE_MCP = ROOT / "e2e/fake_mcp_server.py"
MARKER = "API_DOCS_PROBE"

# The cell lists what the model must be told about: a label and the pattern
# that names it, for each binding, each public member of an object binding,
# and each member of a run job handle. INTERNAL is plumbing the kernel or the
# remote relay calls, not part of the model's API. CHILD_ONLY is told only to
# child agents, in the task instructions agents/extension.gleam gives them.
# Members minted from this session's own catalogs, its slash commands and its
# MCP servers, are data the model reads from commands.catalog() and mcp.tools().
PROBE = r"""
import inspect, json, re, sys
import albedo

INTERNAL = {"run.Job.claim", "agents.Agents.spawn"}
CHILD_ONLY = {"agents.progress"}
minted = {f"commands.{row['method']}" for row in await commands.catalog()}
minted |= {
    f"mcp.{key}"
    for key, held in vars(mcp).items()
    if isinstance(held, sys.modules["albedo_plugins.mcp"].Server)
}
needed = []
for name, value in albedo.bindings.items():
    if isinstance(value, (dict, type)):
        needed.append([name, re.escape(name)])
        continue
    if inspect.isfunction(value):
        needed.append([f"{name}(", re.escape(f"{name}(")])
        continue
    kind = type(value)
    for attribute in dir(kind) + list(vars(value)):
        owner = f"{kind.__module__.split('.')[-1]}.{kind.__name__}.{attribute}"
        label = f"{name}.{attribute}"
        if (
            attribute.startswith("_")
            or owner in INTERNAL
            or label in CHILD_ONLY | minted
        ):
            continue
        needed.append([label, rf"\b{re.escape(name)}\.{re.escape(attribute)}\b"])
job = sys.modules["albedo_plugins.run"].Job
members = [
    name
    for name, _ in inspect.getmembers(job, callable)
    if not name.startswith("_") and f"run.Job.{name}" not in INTERNAL
]
for name in members + ["id", "command", "exit_code", "duration", "timed_out"]:
    needed.append([f"job.{name}", rf"\bjob\.{name}\b"])
# The modules the kernel set up, as the daemon passed them (albedo_cells.open_link).
loaded = json.loads(sys.argv[3] if sys.argv[1:2] == ["--run"] else sys.argv[1])
# Rubedo: the docs the prompt points to and the model reads on demand.
guides = [mcp.guide(t) for t in sys.modules["albedo_plugins.mcp"].GUIDES]
guides += [cells.guide(t) for t in sys.modules[type(cells).__module__].GUIDES]
print(json.dumps({"needed": needed, "loaded": loaded, "guides": guides}))
"""


def _platforms_value(node: ast.stmt) -> ast.expr | None:
    if (
        isinstance(node, ast.AnnAssign)
        and isinstance(node.target, ast.Name)
        and node.target.id == "PLATFORMS"
    ):
        return node.value
    if isinstance(node, ast.Assign) and any(
        isinstance(target, ast.Name) and target.id == "PLATFORMS"
        for target in node.targets
    ):
        return node.value
    return None


def _module_platforms(source: str) -> tuple[str, ...] | None:
    """Read a top-level `PLATFORMS = (...)` tuple literal, if declared."""
    for node in ast.parse(source).body:
        expr = _platforms_value(node)
        if expr is not None:
            return tuple(ast.literal_eval(expr))
    return None


def shipped_bindings() -> list[str]:
    """Every shipped plugin module with a `setup` supported on this platform:
    what some extension must declare for the kernel to load it."""
    names = []
    for path in sorted(PLUGINS.iterdir()):
        source = path / "__init__.py" if path.is_dir() else path
        if path.name.startswith("_") or source.suffix != ".py" or not source.exists():
            continue
        text_body = source.read_text()
        if re.search(r"^(async )?def setup\(", text_body, re.MULTILINE):
            platforms = _module_platforms(text_body)
            if platforms is not None and sys.platform not in platforms:
                continue
            names.append(path.stem if path.is_file() else path.name)
    return names


def reply(request: dict[str, Any]) -> Reply:
    last = request["input"][-1]
    if last.get("type") == "function_call_output":
        return text("done")
    if MARKER in json.dumps(last.get("content", "")):
        return python(PROBE)
    return text("ok")


def with_fake_mcp(app: Albedo) -> None:
    (app.home / "extensions.json").write_text(
        json.dumps(
            {
                "models": {"refreshHours": 0},
                "mcp": {
                    "servers": {
                        "fake": {
                            "type": "stdio",
                            "command": sys.executable,
                            "args": [str(FAKE_MCP)],
                        }
                    }
                },
            }
        )
    )


def catalog(app: Albedo, session: str) -> dict[str, Any]:
    with app.api(f"/sessions/{session}/catalog?kind=extensions&limit=200") as response:
        return json.load(response)


def extensions(catalog: dict[str, Any]) -> list[dict[str, Any]]:
    """The installed extensions the daemon runs."""
    return [
        row
        for row in catalog["discovery"]["candidates"]
        if row["kind"] == "extension" and not row["quarantined"]
    ]


def test_every_public_call_is_named_for_the_model() -> None:
    with (
        Provider(reply) as provider,
        Albedo(provider, protocol="responses", prepare=with_fake_mcp) as app,
    ):
        session = app.session()
        # A session runs one compaction strategy; none declares a module.
        enabled = {
            row["preference_key"]: True
            for row in extensions(catalog(app, session))
            if "compaction" not in row["extension"]["plugins"]
        }
        app.patch_session(session, {"selection": {"extensions": enabled}})
        with app.api(f"/sessions/{session}/reload", {"target": "session"}) as response:
            assert json.load(response)["session"]["state"] == "applied"
        before = len(provider.requests)
        app.prompt(session, MARKER).close()
        app.idle(session, timeout=60)
        requests = [entry["request"] for entry in provider.requests[before:]]
        assert len(requests) == 2, requests
        probe = json.loads(
            cell_output(
                next(
                    item["output"]
                    for item in reversed(requests[1]["input"])
                    if item.get("type") == "function_call_output"
                )
            )
        )

        # Rubedo serves some docs from mcp.guide() and cells.guide(), which
        # the prompt names: what those return counts as told.
        given = json.dumps(requests[0]) + "\n".join(probe["guides"])
        unloaded = sorted(set(shipped_bindings()) - set(probe["loaded"]))
        assert unloaded == [], "shipped bindings that no extension loaded"
        missing = [
            label for label, pattern in probe["needed"] if not re.search(pattern, given)
        ]
        assert sorted(set(missing)) == [], "public API the model is never told about"
