"""A cell through the daemon's real Python tool and kernel process, and the
result the model receives. What a kernel does with a cell is checked in a
kernel with no daemon under test/harness, and the cell result codec in
apps/albedo/test/albedo/kernel."""

import json
from typing import Any

from harness import Albedo, Provider, Reply, cell_result, python, text


class Model:
    """Runs `code` as a cell, or calls `tool` with exactly `arguments`."""

    def __init__(self) -> None:
        self.code = ""
        self.arguments: dict[str, Any] | None = None
        self.tool = "python"

    def __call__(self, request: dict[str, Any]) -> Reply:
        if request["messages"][-1].get("role") != "user":
            return text("done")
        if self.arguments is not None:
            return Reply("python", tool_name=self.tool, tool_arguments=self.arguments)
        return python(self.code)


def results(app: Albedo, session: str, tool: str) -> list[dict[str, Any]]:
    return [
        json.loads(part["value"])
        for entry in app.history(session)["items"]
        if entry["kind"] == "tool_result" and entry["tool"]["name"] == tool
        for part in entry["content"]
        if part["kind"] == "json" and part["field"] == "result"
    ]


def run_cell(app: Albedo, model: Model, session: str, code: str) -> dict[str, Any]:
    """The result of one prompt's cell, the latest in the session."""
    model.code = code
    app.prompt(session, "use the Python tools").close()
    app.idle(session)
    latest = results(app, session, "python")[-1]
    assert latest["status"] == "ok", latest
    return latest


def call(app: Albedo, model: Model, session: str, arguments: dict[str, Any]) -> None:
    """One call to the python tool made with exactly these arguments."""
    model.arguments = arguments
    app.prompt(session, "call the Python tool").close()
    app.idle(session)
    model.arguments = None


def sent(provider: Provider) -> dict[str, Any]:
    """The latest python result as the provider received it."""
    return next(
        cell_result(message["content"])
        for record in reversed(provider.requests)
        for message in reversed(record["request"]["messages"])
        if message.get("role") == "tool"
    )


def test_results_reach_the_model_as_a_json_line_then_the_output() -> None:
    model = Model()
    with Provider(model) as provider, Albedo(provider) as app:
        session = app.session()
        run_cell(app, model, session, "print('one\\n\\t\"two\"')\n41 + 1")
        ok = sent(provider)
        assert ok["output"] == 'one\n\t"two"\n'
        assert (ok["status"], ok["value"]) == ("ok", "42")
        assert "cell_id" not in ok
        assert "truncated" not in ok
        # An awaiting cell without a final expression has no value, and a
        # regex in a plain string runs without a SyntaxWarning riding along.
        run_cell(
            app,
            model,
            session,
            "for _ in range(1):\n    await asyncio.sleep(0)\nre.findall('\\d', 'a1')",
        )
        quiet = sent(provider)
        assert (quiet["output"], quiet["value"]) == ("", "['1']")
        run_cell(app, model, session, "for _ in range(1):\n    await asyncio.sleep(0)")
        assert "value" not in sent(provider)
        # The kernel's interpreter carries the bundled Pydantic 2 itself.
        bundled = run_cell(
            app,
            model,
            session,
            "import sys, pydantic\nfrom pathlib import Path\n(pydantic.VERSION[:2], "
            "Path(pydantic.__file__).is_relative_to(Path(sys.prefix).resolve()))",
        )
        assert bundled["value"] == "('2.', True)"
        run_cell(app, model, session, "print('x' * 40000)")
        big = sent(provider)
        assert big["truncated"]
        assert len(big["output"]) < 33 * 1024
        assert "[output was 40001 bytes" in big["output"]
        # A failure names the cell's own frames as <cell>, not the kernel's.
        code = "\n".join(f"x{i} = {i}" for i in range(11)) + "\nprint(x11)"
        call(app, model, session, {"code": code})
        failed = sent(provider)
        assert failed["status"] == "error"
        assert 'File "<cell>", line 12' in failed["output"]
        assert "NameError" in failed["output"]
        assert "albedo_cells.py" not in failed["output"]
        assert "await cells.run(" in failed["repair"]
        assert "check=True)" in failed["repair"]
        assert "cell_id" not in failed
