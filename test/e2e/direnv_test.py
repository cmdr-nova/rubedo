"""A workspace's .envrc reaches run() jobs once the person lets it load.

Before a choice the folder asks and jobs start without it; after "load",
direnv trusts the file and the next job starts in its environment (PATH_add
included, so its tools are found by name); an edit makes direnv block the
file again, the folder asks again, and jobs lose the environment; "ignore"
keeps them without it. Runs the real direnv, with its allow list in the
test's own XDG directories.
"""

import json
import shutil
import unittest
import urllib.error
import urllib.parse

from harness import Albedo, Provider, exclusive, python, text

ENVRC = "export ALBEDO_DIRENV_PROBE=from-envrc\nPATH_add bin\n"
PROBE = '#!/bin/sh\necho "probe:${ALBEDO_DIRENV_PROBE-unset}"\n'


@exclusive
@unittest.skipUnless(shutil.which("direnv"), "needs direnv")
class DirenvTests(unittest.TestCase):
    def setUp(self):
        self.cells = []

        def script(request):
            if request["messages"][-1].get("role") == "user" and self.cells:
                return python(self.cells.pop(0))
            return text("ok")

        def prepare(app):
            # direnv's allow list and config live here, never the developer's
            for name in ("XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME"):
                app.env[name] = str(app.root / name.lower())

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def folder(self, workspace, choice=None):
        query = urllib.parse.urlencode({"workspace": str(workspace)})
        body = None if choice is None else {"choice": choice}
        method = None if choice is None else "PUT"
        with self.app.api(
            f"/extensions/direnv/folders?{query}", body, method=method
        ) as response:
            return json.load(response)

    def job(self, session, program):
        self.cells.append(
            f"job = run({program!r})\nawait job\nprint(job.tail().strip())"
        )
        self.app.prompt(session, "run it").close()
        self.app.idle(session)
        results = [
            json.loads(part["value"])
            for entry in self.app.history(session)["items"]
            if entry["kind"] == "tool_result" and entry["tool"]["name"] == "python"
            for part in entry["content"]
            if part["kind"] == "json" and part["field"] == "result"
        ]
        self.assertEqual(results[-1]["status"], "ok", results[-1])
        return results[-1]["output"].strip()

    def test_jobs_load_the_envrc_only_while_the_person_lets_them(self):
        workspace = self.app.root / "project"
        (workspace / "bin").mkdir(parents=True)
        (workspace / ".envrc").write_text(ENVRC)
        probe = workspace / "bin" / "probe"
        probe.write_text(PROBE)
        probe.chmod(0o755)
        session = self.app.session(workspace)

        asked = self.folder(workspace)
        self.assertEqual(asked["envrc"], str(workspace / ".envrc"))
        self.assertEqual(
            (asked["ask"], asked["choice"], asked["allowed"]), (True, None, False)
        )
        self.assertEqual(self.job(session, str(probe)), "probe:unset")

        loaded = self.folder(workspace, "load")
        self.assertEqual(
            (loaded["ask"], loaded["choice"], loaded["allowed"]), (False, "load", True)
        )
        output = self.job(session, "probe")
        self.assertIn("direnv: loading", output)
        self.assertTrue(output.endswith("probe:from-envrc"), output)
        # unchanged, the environment stays and direnv has nothing to say
        self.assertEqual(self.job(session, "probe"), "probe:from-envrc")

        (workspace / ".envrc").write_text(ENVRC + "export SECOND=1\n")
        self.assertEqual(self.folder(workspace)["ask"], True)
        output = self.job(session, str(probe))
        self.assertIn("changed since it was allowed", output)
        self.assertNotIn("direnv allow", output)
        self.assertTrue(output.endswith("probe:unset"), output)

        ignored = self.folder(workspace, "ignore")
        self.assertEqual((ignored["ask"], ignored["choice"]), (False, "ignore"))
        self.assertEqual(
            self.job(session, str(probe)), "direnv: unloading\nprobe:unset"
        )
        self.assertEqual(self.job(session, str(probe)), "probe:unset")

    def test_a_folder_without_an_envrc_has_nothing_to_load(self):
        workspace = self.app.root / "plain"
        workspace.mkdir()
        plain = self.folder(workspace)
        self.assertEqual((plain["envrc"], plain["ask"]), (None, False))
        self.assertIsNotNone(plain["problem"])
        with self.assertRaises(urllib.error.HTTPError) as refused:
            self.folder(workspace, "load")
        self.assertEqual(refused.exception.code, 409)
        self.assertEqual(json.load(refused.exception)["code"], "no_envrc")
