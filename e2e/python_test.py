"""A cell through the daemon's real Python tool and kernel process, and the
result the model receives. What a kernel does with a cell is checked in a
kernel with no daemon under test/harness, and the cell result codec in
apps/albedo/test/albedo/kernel."""

import json
import unittest
from typing import Any

from harness import Albedo, Provider, Reply, cell_result, python, text


class PythonToolsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.arguments: dict[str, Any] | None = None
        self.tool = "python"

        def script(request: dict[str, Any]) -> Reply:
            if request["messages"][-1].get("role") == "user":
                if self.arguments is not None:
                    return Reply(
                        "python", tool_name=self.tool, tool_arguments=self.arguments
                    )
                return python(self.code)
            return text("done")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def run_cell(self, code: str, session: str) -> dict[str, Any]:
        """The result of one prompt's cell, the latest in the session."""
        self.code = code
        self.app.prompt(session, "use the Python tools").close()
        self.app.idle(session)
        results = [
            json.loads(part["value"])
            for entry in self.app.history(session)["items"]
            if entry["kind"] == "tool_result" and entry["tool"]["name"] == "python"
            for part in entry["content"]
            if part["kind"] == "json" and part["field"] == "result"
        ]
        self.assertEqual(results[-1]["status"], "ok", results[-1])
        return results[-1]

    def sent(self) -> dict[str, Any]:
        """The latest python result as the provider received it."""
        return next(
            cell_result(message["content"])
            for record in reversed(self.provider.requests)
            for message in reversed(record["request"]["messages"])
            if message.get("role") == "tool"
        )

    def test_results_reach_the_model_as_a_json_line_then_the_output(self) -> None:
        session = self.app.session()
        self.run_cell("print('one\\n\\t\"two\"')\n41 + 1", session)
        ok = self.sent()
        self.assertEqual(ok["output"], 'one\n\t"two"\n')
        self.assertEqual((ok["status"], ok["value"]), ("ok", "42"))
        self.assertNotIn("cell_id", ok)
        self.assertNotIn("truncated", ok)
        # An awaiting cell without a final expression has no value, and a
        # regex in a plain string runs without a SyntaxWarning riding along.
        self.run_cell(
            "for _ in range(1):\n    await asyncio.sleep(0)\nre.findall('\\d', 'a1')",
            session,
        )
        quiet = self.sent()
        self.assertEqual((quiet["output"], quiet["value"]), ("", "['1']"))
        self.run_cell("for _ in range(1):\n    await asyncio.sleep(0)", session)
        self.assertNotIn("value", self.sent())
        # The kernel's interpreter carries the bundled Pydantic 2 itself.
        bundled = self.run_cell(
            "import sys, pydantic\nfrom pathlib import Path\n(pydantic.VERSION[:2], "
            "Path(pydantic.__file__).is_relative_to(Path(sys.prefix).resolve()))",
            session,
        )
        self.assertEqual(bundled["value"], "('2.', True)")
        self.run_cell("print('x' * 40000)", session)
        big = self.sent()
        self.assertTrue(big["truncated"])
        self.assertLess(len(big["output"]), 33 * 1024)
        self.assertIn("[output was 40001 bytes", big["output"])
        # A failure names the cell's own frames as <cell>, not the kernel's.
        code = "\n".join(f"x{i} = {i}" for i in range(11)) + "\nprint(x11)"
        self.call({"code": code}, session)
        failed = self.sent()
        self.assertEqual(failed["status"], "error")
        self.assertIn('File "<cell>", line 12', failed["output"])
        self.assertIn("NameError", failed["output"])
        self.assertNotIn("albedo_cells.py", failed["output"])
        self.assertIn("await cells.run(", failed["repair"])
        self.assertIn("check=True)", failed["repair"])
        self.assertNotIn("cell_id", failed)

    def call(
        self, arguments: dict[str, Any], session: str, tool: str = "python"
    ) -> dict[str, Any]:
        """The result of one call to `tool` made with exactly these arguments."""
        self.arguments, self.tool = arguments, tool
        self.app.prompt(session, "call the Python tool").close()
        self.app.idle(session)
        self.arguments, self.tool = None, "python"
        return [
            json.loads(part["value"])
            for entry in self.app.history(session)["items"]
            if entry["kind"] == "tool_result" and entry["tool"]["name"] == tool
            for part in entry["content"]
            if part["kind"] == "json" and part["field"] == "result"
        ][-1]
