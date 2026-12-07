"""Artifacts made from a cell and served by the daemon.

The defect class: the Python module's uploads and the host calls behind them
disagree, so a page made or revised in a cell is stored, traced or served
differently from what the cell wrote, or an artifact does not outlive its
session. The module runs in the real kernel and the pages are read through
the daemon's frame routes, so only the assembled system joins them. The frame
routes' caching, `latest/` waits and file selectors are tested in
extensions/artifacts/test, and the address and bridge rules there too. See
extensions/artifacts/README.md."""

import json
import unittest
import urllib.error
from typing import Any

from harness import Albedo, Provider, Reply, fresh_prompt, python, text

PAGE = (
    "<!doctype html><html><HEAD lang=en><title>timeline</title></HEAD>"
    "<body><p>hé</p><script src='app.js'></script></body></html>"
)

# Each prompt is the cell the scripted model runs for it; `ID` is the
# artifact the test made first.
CELLS = {
    "make": (
        "a = await artifacts.create('release timeline', files={'index.html': PAGE, "
        "'app.js': 'console.log(1)', 'img/dot.bin': bytes(range(256)), 'notes/a "
        "note.txt': 'hi'})\nprint(json.dumps(a))"
    ),
    "revise script": (
        "a = await artifacts.update(ID, files={'app.js': 'console.log(2)', "
        "'img/dot.bin': None})\nprint(json.dumps(a))"
    ),
}


class ArtifactsTest(unittest.TestCase):
    def setUp(self) -> None:
        self.artifact = ""

        def script(request: dict[str, Any]) -> Reply:
            prompt = fresh_prompt(request)
            if prompt in CELLS:
                prelude = f"import json\nPAGE = {PAGE!r}\nID = {self.artifact!r}\n"
                return python(prelude + CELLS[prompt])
            return text("done")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def run_cell(self, session: str, prompt: str) -> tuple[str, dict[str, Any]]:
        """The cell's printed output and the trace it left."""
        self.app.prompt(session, prompt).close()
        self.app.idle(session)
        tool = [
            entry
            for entry in self.app.history(session)["items"]
            if entry["kind"] == "tool_result"
        ][-1]
        result = next(
            json.loads(part["value"])
            for part in tool["content"]
            if part["kind"] == "json" and part["field"] == "result"
        )
        self.assertEqual(result["status"], "ok", result)
        trace = next(
            (part["trace"] for part in tool["content"] if part["kind"] == "trace"),
            {"activities": []},
        )
        return result["output"].strip(), trace

    def get(
        self, path: str, headers: dict[str, str] | None = None
    ) -> tuple[int, dict[str, str], bytes]:
        with self.app.api(path, headers=headers) as response:
            return response.status, dict(response.getheaders()), response.read()

    def refused(self, path: str, method: str | None = None, body: Any = None) -> int:
        try:
            self.app.api(path, body, method=method).close()
        except urllib.error.HTTPError as error:
            return error.code
        self.fail(f"{path} was served")

    def test_an_artifact_is_made_revised_served_and_kept(self) -> None:
        session = self.app.session()
        output, trace = self.run_cell(session, "make")
        made = json.loads(output)
        self.artifact = made["id"]
        self.assertRegex(self.artifact, r"^[a-z0-9]{12}$")
        self.assertEqual(made["version"], 1)
        self.assertEqual(made["title"], "release timeline")
        self.assertEqual(
            [a for a in trace["activities"] if a["kind"] == "artifact"],
            [
                {
                    "kind": "artifact",
                    "target": "release timeline",
                    "artifact": {"id": self.artifact, "version": 1},
                }
            ],
        )

        status, _, body = self.get(f"/extensions/artifacts/items?session={session}")
        listed = json.loads(body)["items"]
        self.assertEqual([item["id"] for item in listed], [self.artifact])
        item = listed[0]
        self.assertRegex(item["key"], r"^[0-9a-f]{32}$")
        self.assertFalse(item["session_deleted"])
        self.assertEqual(item["entry"], "index.html")
        frame = f"/extensions/artifacts/frame/{self.artifact}.{item['key']}"

        # The entry page gets the bridge right after its head opens, in the
        # page's own bytes; other files are served as they are, for good.
        status, headers, page = self.get(frame + "/1/")
        self.assertEqual(status, 200)
        self.assertTrue(headers["content-type"].startswith("text/html"))
        self.assertTrue(
            page.startswith(
                b"<!doctype html><html><HEAD lang=en><script>window.__albedo="
            )
        )
        self.assertIn("hé".encode(), page)
        self.assertIn(b"window.albedo", page)
        status, headers, script = self.get(frame + "/1/app.js")
        self.assertEqual(script, b"console.log(1)")
        self.assertTrue(headers["content-type"].startswith("text/javascript"))
        self.assertIn("immutable", headers["cache-control"])
        self.assertEqual(self.get(frame + "/1/img/dot.bin")[2], bytes(range(256)))
        self.assertEqual(self.get(frame + "/1/notes/a%20note.txt")[2], b"hi")

        # files= changes only what it names; the first version stays as it was.
        output, trace = self.run_cell(session, "revise script")
        self.assertEqual(json.loads(output)["version"], 2)
        self.assertEqual(self.get(frame + "/2/app.js")[2], b"console.log(2)")
        self.assertEqual(self.refused(frame + "/2/img/dot.bin"), 404)
        self.assertEqual(self.get(frame + "/1/app.js")[2], b"console.log(1)")

        status, _, body = self.get(f"/extensions/artifacts/items/{self.artifact}")
        detail = json.loads(body)
        self.assertEqual([v["version"] for v in detail["history"]], [2, 1])
        self.assertEqual(detail["versions"], 2)

        # Deleting the session leaves the artifact, marked as from a deleted
        # session; deleting the artifact removes it and its pages.
        resource = f"/sessions/{session}/configuration"
        with self.app.api(resource) as response:
            validator = response.getheader("ETag")
            response.read()
        self.app.api(
            resource.removesuffix("/configuration"),
            method="DELETE",
            headers={"If-Match": validator},
        ).close()
        item = json.loads(self.get("/extensions/artifacts/items")[2])["items"]
        mine = [entry for entry in item if entry["id"] == self.artifact][0]
        self.assertTrue(mine["session_deleted"])
        self.assertIsNone(mine["session_name"])
        self.assertEqual(self.get(frame + "/1/app.js")[2], b"console.log(1)")
        with self.app.api(
            f"/extensions/artifacts/items/{self.artifact}", method="DELETE"
        ) as response:
            self.assertEqual(response.status, 204)
        self.assertEqual(
            self.refused(f"/extensions/artifacts/items/{self.artifact}"), 404
        )
        self.assertEqual(self.refused(frame + "/1/app.js"), 404)


if __name__ == "__main__":
    unittest.main()
