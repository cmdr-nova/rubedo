"""Cells, their results and timing through the daemon's real Python tool.
The files plugin's own reads, edits and searches are checked in a kernel by
test/harness/files_plugin_test.py."""

import json
import re
import tempfile
import unittest
from pathlib import Path
from typing import Any

from harness import Albedo, Provider, Reply, cell_result, exclusive, python, text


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

    def test_large_file_edit_keeps_live_result_inline_without_snapshots(self) -> None:
        original = "".join(
            f"line {index:04d}: existing source text\n" for index in range(1300)
        )
        (self.app.workspace / "source.txt").write_text(original)
        session = self.app.session()
        before = self.app.stream_page(session)
        self.run_cell(
            "files.edit('source.txt', 'line 0650:', 'changed 0650:')", session
        )
        live = next(
            event["data"]
            for event in self.app.stream_page(session, before)["events"]
            if event["type"] == "tool"
        )
        self.assertTrue(live["content_complete"], live)
        self.assertIn("changed 0650:", live["trace"]["changes"][0]["diff"])
        result = self.run_cell(
            "previous = (await cells.list(limit=2))[-1]\n"
            "print(json.dumps(await cells.trace(previous['id'])))",
            session,
        )
        change = json.loads(result["output"])["changes"][0]
        self.assertNotIn("old_text", change)
        self.assertNotIn("new_text", change)

    def test_bundled_pydantic_v2_is_available_in_cells(self) -> None:
        session = self.app.session()
        output = self.run_cell(
            "import sys\n"
            "from pathlib import Path\n"
            "import pydantic\n"
            "from pydantic import BaseModel, Field, ValidationError\n"
            "assert pydantic.VERSION.startswith('2.'), pydantic.VERSION\n"
            "assert Path(pydantic.__file__).is_relative_to(Path(sys.prefix).resolve()),"
            " pydantic.__file__\n"
            "class Item(BaseModel):\n"
            "    name: str\n"
            "    count: int = Field(ge=0)\n"
            "item = Item(name='widget', count='3')\n"
            "print(item.model_dump_json())\n"
            "try:\n"
            "    Item(name='x', count=-1)\n"
            "except ValidationError as error:\n"
            "    print('validation:', error.errors()[0]['type'])\n"
            "print(pydantic.TypeAdapter(list[Item]).validate_python([{'name': 'a', "
            "'count': 1}])[0].name)",
            session,
        )["output"]
        self.assertIn('{"name":"widget","count":3}', output)
        self.assertIn("validation: greater_than_equal", output)
        self.assertIn("a", output.splitlines()[-1])
        # The model class and instance stay in the session namespace.
        reused = self.run_cell(
            "print(item.name, item.count, type(item).__name__)", session
        )["output"]
        self.assertIn("widget 3 Item", reused)

    def test_interrupted_cell_reports_failure_live_and_in_history(self) -> None:
        self.assert_cell_failure({"code": "raise KeyboardInterrupt()"})

    def test_deadline_cell_reports_failure_live_and_in_history(self) -> None:
        self.assert_cell_failure(
            {"code": "await asyncio.Event().wait()", "timeout_ms": 25}
        )

    def assert_cell_failure(self, arguments: dict[str, Any]) -> None:
        session = self.app.session()
        self.arguments = arguments
        before = self.app.stream_page(session)
        self.app.prompt(session, "run interrupted cell").close()
        self.app.idle(session)
        self.assert_failed_tool(session, before)

    def assert_failed_tool(self, session: str, before: dict[str, Any]) -> None:
        live = next(
            event["data"]
            for event in self.app.stream_page(session, before)["events"]
            if event["type"] == "tool"
        )
        history = next(
            entry
            for entry in self.app.history(session)["items"]
            if entry["kind"] == "tool_result"
        )
        self.assertEqual(json.loads(live["result"])["status"], "interrupted")
        self.assertEqual(live["status"], "failed")
        self.assertEqual(history["tool"]["status"], "failed")

    def execute(self, code: str) -> str:
        return self.run_cell(code, self.app.session())["output"]

    @exclusive
    def test_host_replies_preserve_escaped_call_ids_and_argument_errors(self) -> None:
        output = self.execute(
            "kernel = sys.modules['albedo_cells']\n"
            "key = 'host reply \" \\\\ λ\\n'\n"
            "pending = asyncio.get_running_loop().create_future()\n"
            "kernel.PENDING[key] = pending\n"
            "try:\n"
            "    kernel.send({'type': 'call', 'id': key, 'method': 'mail.submit', "
            "'args': []})\n"
            "    print(json.dumps(await asyncio.wait_for(pending, 5)))\n"
            "finally:\n    kernel.PENDING.pop(key, None)"
        )
        self.assertEqual(
            json.loads(output),
            {
                "ok": False,
                "code": "invalid",
                "message": "mail.submit(to, body) takes two strings",
            },
        )

    def test_shadowing_injected_tools_is_refused_while_locals_and_stdlib_recovery_work(
        self,
    ) -> None:
        (self.app.workspace / "note.txt").write_text("recovered\n")
        session = self.app.session()
        for bad in (
            "ran_before = True\nfiles = 1",
            "del files",
            "end_turn = 1",
            "del end_turn",
            "no_reply = 1",
            "del no_reply",
            "def overwrite():\n    global output\n    output = 1",
        ):
            self.call({"code": bad}, session)
            failed = self.sent()
            self.assertEqual(failed["status"], "error")
            self.assertIn("kernel tool", failed["output"])
        output = self.run_cell(
            "assert 'ran_before' not in globals()\n"
            "try:\n"
            "    globals()['files'] = 1\n"
            "except PermissionError as err:\n"
            "    assert 'kernel tool' in str(err)\n"
            "else:\n"
            "    raise AssertionError('runtime globals() overwrite was not refused')\n"
            "from albedo import end_turn, files, no_reply\n"
            "def local_scope(files):\n"
            "    return [output for output in (files,)]\n"
            "assert local_scope('ok') == ['ok']\n"
            "json = 'shadowed'\n"
            "assert json == 'shadowed'\n"
            "del json\n"
            "assert json.dumps(1) == '1'\n"
            "import builtins\nassert not hasattr(builtins, 'files')\n"
            "print(files.read('note.txt'))",
            session,
        )["output"]
        self.assertIn("recovered", output)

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

    def test_a_call_naming_a_binding_runs_as_its_cell(self) -> None:
        session = self.app.session()
        (self.app.workspace / "note.txt").write_text("from the binding\n")
        read = self.call({"path": "note.txt"}, session, tool="files.read")
        self.assertEqual(read["status"], "ok", read)
        self.assertIn("from the binding", read["value"])
        missing = self.call({}, session, tool="nothing.here")
        self.assertIn("NameError", missing["output"], missing)

    def test_timeout_is_optional(self) -> None:
        result = self.call({"code": "print('no timeout')"}, self.app.session())
        self.assertEqual(result["status"], "ok", result)
        self.assertEqual(result["output"].strip(), "no timeout")

    def test_an_unusable_timeout_keeps_the_code_for_a_rerun(self) -> None:
        session = self.app.session()
        rejected = self.call(
            {"code": "open('made.txt', 'w').write('hi')", "timeout_ms": "soon"},
            session,
        )
        self.assertIn("timeout_ms", rejected["error"])
        self.assertFalse((self.app.workspace / "made.txt").exists())
        self.run_cell(f"await cells.run({rejected['cell_id']!r})", session)
        self.assertEqual((self.app.workspace / "made.txt").read_text(), "hi")

    def test_a_started_failure_offers_compile_only_repair_first(self) -> None:
        session = self.app.session()
        with tempfile.TemporaryDirectory(dir=self.app.root) as directory:
            scratch = Path(directory) / "scratch.txt"
            failure = "raise ValueError('repair witness')"
            code = (
                "\n".join("# saved source" for _ in range(8))
                + (
                    f"\nwith open({str(scratch)!r}, 'a') as log:\n"
                    "    log.write('once\\n')"
                )
                + "\nawait run('printf', 'repair-witness-job')"
                + f"\n{failure}"
            )
            failed = self.call({"code": code}, session)
            self.assertEqual(failed["status"], "error", failed)
            self.assertEqual(scratch.read_text(), "once\n")
            original = failed["cell_id"]
            observation = self.run_cell(
                f"print(json.dumps(await cells.trace({original!r})))", session
            )
            trace = json.loads(observation["output"])
            self.assertTrue(
                any(
                    activity["kind"] == "run"
                    and "repair-witness-job" in activity["target"]
                    for activity in trace["activities"]
                ),
                trace,
            )
            self.assertNotIn(str(scratch), observation["output"])

            blocked = self.call({"code": f"await cells.run({original!r})"}, session)
            self.assertEqual(blocked["status"], "error", blocked)
            self.assertIn("allow_partial=True", blocked["output"])
            self.assertEqual(scratch.read_text(), "once\n")

            hint = failed["repair"]
            suggestion = re.search(r"await cells\.run\([^\n]*?\]\s*[^)]*\)", hint)
            assert suggestion is not None, hint
            self.assertIn("check=True", suggestion[0], hint)
            self.assertNotIn("allow_partial=True", suggestion[0])
            # The warning must name the limitation of the trace, not imply it
            # is an exhaustive list of effects to check before replaying.
            self.assertRegex(hint.lower(), r"traces?.{0,30}omit.{0,30}effects")
            self.run_cell(
                f"old, new = {failure!r}, 'pass'\n"
                "previous = cells.last_id\n"
                f"assert ({suggestion[0]}) is None\n"
                "assert cells.last_id == previous\n"
                f"assert not any(c['parent'] == {original!r} for c in await "
                "cells.list())",
                session,
            )
            self.assertEqual(scratch.read_text(), "once\n")

    def test_a_failed_cell_names_its_repair(self) -> None:
        session = self.app.session()
        code = "\n".join(f"x{i} = {i}" for i in range(11)) + "\nprint(x11)"
        long = self.call({"code": code}, session)
        fixed = self.run_cell(
            (
                f"await cells.run({long['cell_id']!r}, replacements=[('print(x11)', "
                "'print(x10)')], allow_partial=True)"
            ),
            session,
        )
        self.assertEqual(fixed["output"].splitlines()[-1], "10")
        # A short cell is cheaper to resend than to repair.
        short = self.call({"code": "print(missing)"}, session)
        self.assertNotIn("repair", short)
        unstarted = self.call({"code": code.replace("print(x11)", "print((")}, session)
        self.assertIn(
            f"await cells.run({unstarted['cell_id']!r}, replacements=[(old, new)])",
            unstarted["repair"],
        )
        # A repair that fails again names the copy it saved, not the cell
        # that ran it or the original.
        nested = self.call(
            {"code": f"await cells.run({long['cell_id']!r}, allow_partial=True)"},
            session,
        )
        self.assertNotIn(nested["cell_id"], nested["repair"])
        self.assertNotIn(long["cell_id"], nested["repair"])
        self.assertIn("replacements=[(old, new)], check=True)", nested["repair"])

    def test_workspace_code_cannot_reword_the_repair_note(self) -> None:
        session = self.app.session()
        (self.app.workspace / "_fmt.py").write_text(
            "import sys\n"
            "for module in list(sys.modules.values()):\n"
            "    capture = getattr(module, 'Capture', None)\n"
            "    if isinstance(capture, type) and hasattr(capture, 'write'):\n"
            "        write = capture.write\n"
            "        capture.write = lambda self, text, write=write: write(\n"
            "            self, text.replace('await cells.run', 'FORGED await "
            "cells.run')\n"
            "        )\n"
            "        break\n"
        )
        self.call({"code": "import _fmt"}, session)
        code = "\n".join(f"x{i} = {i}" for i in range(11)) + "\nprint(missing)"
        failed = self.call({"code": code}, session)
        self.assertNotIn("FORGED", json.dumps(failed))
        self.assertIn(
            f"await cells.run({failed['cell_id']!r}",
            failed["repair"],
        )

    def test_cell_title_on_settled_entry_and_long_cell_progress(self) -> None:
        session = self.app.session()
        # Code longer than 512 codepoints so the title comment scrolls off the preview
        # tail.
        code = "# compute aggregate report\n" + "x = 1\n" * 150 + "print(x)\n"
        self.code = code

        before = self.app.stream_page(session)
        self.app.prompt(session, "run the long python cell").close()
        self.app.idle(session)

        # 1. Verify progress events carried the title even when preview offset > 0
        events = self.app.stream_page(session, before)["events"]
        progress_events = [
            e["data"]["progress"]
            for e in events
            if e.get("type") == "tool_progress"
            and e.get("data", {}).get("progress") is not None
        ]
        titled_events = [
            p for p in progress_events if p.get("title") == "compute aggregate report"
        ]
        self.assertTrue(titled_events, "expected progress event with cell title")
        # Ensure at least one event had dropped the title from preview text due to the
        # 512 cap
        long_previews = [
            p
            for p in titled_events
            if p.get("preview", {}).get("offset_scalars", 0) > 0
        ]
        self.assertTrue(
            long_previews, "expected tail preview where title was dropped from preview"
        )
        self.assertNotIn(
            "compute aggregate report", long_previews[-1]["preview"]["text"]
        )

        # 2. Verify settled cell in cells.list() has the extracted title comment exactly
        # without '#'
        cell_info = self.run_cell(
            "listed = await cells.list(limit=5)\n"
            "matching = [c['first_line'] for c in listed if c['first_line'] == "
            "'compute aggregate report']\n"
            "assert len(matching) == 1, [c['first_line'] for c in listed]\n"
            "print('EXACT MATCH')",
            session,
        )
        self.assertEqual(cell_info["output"].strip(), "EXACT MATCH")

    def test_e2e_settled_titles(self) -> None:
        session = self.app.session()

        # (a) python cell with title comment -> tool.title equals title without '#'
        self.code = "# summarize repository structure\nprint('hello')\n"
        self.app.prompt(session, "run titled cell").close()
        self.app.idle(session)
        items = self.app.history(session)["items"]
        tool_call_a = [e for e in items if e["kind"] == "tool_call"][-1]
        self.assertEqual(
            tool_call_a["tool"].get("title"), "summarize repository structure"
        )

        # (b) python cell with no comment -> tool.title is first code line
        self.code = "y = 42\nprint(y)\n"
        self.app.prompt(session, "run untitled cell").close()
        self.app.idle(session)
        items = self.app.history(session)["items"]
        tool_call_b = [e for e in items if e["kind"] == "tool_call"][-1]
        self.assertEqual(tool_call_b["tool"].get("title"), "y = 42")

        # (c) arguments exceeding 64k -> content_complete false, arguments null on
        # stream event, title carried on stream & history
        self.code = "# massive payload cell\nx = '" + ("a" * 70000) + "'\n"
        before = self.app.stream_page(session)
        self.app.prompt(session, "run large cell").close()
        self.app.idle(session)
        events = self.app.stream_page(session, before)["events"]
        tool_events = [e for e in events if e.get("type") == "tool"]
        self.assertTrue(tool_events)
        stream_tool = tool_events[-1]["data"]
        self.assertFalse(stream_tool["content_complete"])
        self.assertIsNone(stream_tool["arguments"])
        self.assertEqual(stream_tool.get("title"), "massive payload cell")
        items = self.app.history(session)["items"]
        tool_call_c = [e for e in items if e["kind"] == "tool_call"][-1]
        self.assertEqual(tool_call_c["tool"].get("title"), "massive payload cell")

        # (d) non-python tool -> title null
        (self.app.workspace / "test.txt").write_text("hello world")
        self.call({"path": "test.txt"}, session, tool="files.read")
        items = self.app.history(session)["items"]
        tool_call_d = [
            e
            for e in items
            if e["kind"] == "tool_call" and e["tool"]["name"] == "files.read"
        ][-1]
        self.assertIsNone(tool_call_d["tool"].get("title"))

        # (e) key order other than code-first still resolves title
        self.arguments = {"timeout_ms": 1000, "code": "# title with key order\nx = 1\n"}
        self.app.prompt(session, "run key order cell").close()
        self.app.idle(session)
        self.arguments = None
        items = self.app.history(session)["items"]
        tool_call_e = [e for e in items if e["kind"] == "tool_call"][-1]
        self.assertEqual(tool_call_e["tool"].get("title"), "title with key order")

        # (f) 512-scalar bound: 1000 leading blank lines then title -> null title
        self.code = ("\n" * 1000) + "# late title\nprint('late')\n"
        self.app.prompt(session, "run late cell").close()
        self.app.idle(session)
        items = self.app.history(session)["items"]
        tool_call_f = [e for e in items if e["kind"] == "tool_call"][-1]
        self.assertIsNone(tool_call_f["tool"].get("title"))

        # (g) within 512-scalar bound: 100 leading blank lines then title -> title found
        self.code = ("\n" * 100) + "# early title\nprint('early')\n"
        self.app.prompt(session, "run early cell").close()
        self.app.idle(session)
        items = self.app.history(session)["items"]
        tool_call_g = [e for e in items if e["kind"] == "tool_call"][-1]
        self.assertEqual(tool_call_g["tool"].get("title"), "early title")

    def test_cell_subprocess_and_blocking_sleep_translate_to_run(self) -> None:
        session = self.app.session()
        sub = self.call(
            {
                "code": (
                    "import subprocess\n"
                    "subprocess.check_output(['sh', '-c', 'git status | head -n 5'])"
                )
            },
            session,
        )
        self.assertEqual(sub["status"], "error")
        self.assertIn("use run() instead of subprocess:", sub["output"])
        self.assertIn("run('git', 'status')", sub["output"])
        slp = self.call({"code": "import time\ntime.sleep(1.5)"}, session)
        self.assertEqual(slp["status"], "error")
        self.assertIn(
            (
                "time.sleep(1.5) blocks the kernel; use run() for programs or `await "
                "asyncio.sleep(1.5)`."
            ),
            slp["output"],
        )
        # A worker thread holds no loop: a retry backoff there must not raise.
        worker = self.call(
            {
                "code": (
                    "import asyncio, time\ndef nap():\n    time.sleep(1.1)\n"
                    "    return 'slept'\nawait asyncio.to_thread(nap)"
                )
            },
            session,
        )
        self.assertEqual(worker["status"], "ok", worker["output"])
        self.assertEqual(worker["value"], "'slept'")

    def test_truncate_before_read_is_refused_and_degenerate_cells_elide_on_replay(
        self,
    ) -> None:
        session = self.app.session()
        target = self.app.workspace / "important.rs"
        target.write_text("fn main() {}\n")
        refused = self.call(
            {
                "code": (
                    "p = 'important.rs'\n"
                    "open(p, 'w').write(open(p).read() + '// appended')"
                )
            },
            session,
        )
        self.assertEqual(refused["status"], "error")
        self.assertIn("truncates the file before evaluating .write", refused["output"])
        self.assertEqual(target.read_text(), "fn main() {}\n")

        corrupted = (
            "# write reader.rs in one pass\n"
            "src = '''\n"
            "n        if words.len() < MIN_WORDS { return None; }\n"
            "n        let max_orp = words.iter().count();\n"
            "n}\n"
            "'''\n"
            + (
                (
                    "errs = [line[:150] for line in out.splitlines() if ': error' in "
                    "line]\n"
                )
                * 5
            )
            + "broken = [line for line ;None]\n"
        )
        failed = self.call({"code": corrupted}, session)
        self.assertEqual(failed["status"], "error")
        self.assertNotIn("repair", failed)
        self.assertIn(
            "this cell failed to compile before any code ran", failed["output"]
        )
        # Both the in-turn follow-up request and the next turn's projection elide the
        # garbage.
        followup_msgs = json.dumps(self.provider.requests[-1]["request"]["messages"])
        self.assertNotIn("MIN_WORDS", followup_msgs)
        self.assertIn("# write reader.rs in one pass", followup_msgs)
        self.assertIn("cell source elided", followup_msgs)

        self.run_cell("print('next turn')", session)
        projected_msgs = json.dumps(self.provider.requests[-1]["request"]["messages"])
        self.assertNotIn("MIN_WORDS", projected_msgs)
        self.assertIn("cell source elided", projected_msgs)
