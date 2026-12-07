"""An artifact's page in a browser that paired with the daemon that made it.

A real daemon makes an artifact through a kernel cell. `paired.mjs` then
serves web/dist as a static site, pairs headless Chrome with the daemon over
the real relay, opens the artifact from the palette, and reads what its page
found. While the page stays open, a second cell reads the storage the page
saved back from the daemon. This is the only test that loads a real artifact
over a paired connection. It needs the network, so it is not part of the gate.

Run it from the repository root in the Nix development shell, after
`npm --prefix web run build` and a build of native/iroh:

    ALBEDO_E2E_DAEMON_ENV="ALBEDO_IROH_BIN=$PWD/native/iroh/target/debug/albedo-iroh" \
      python3 e2e/run.py ../test/manual/artifact-frame/paired_test.py
"""

import json
import os
import subprocess
import time
import unittest
from pathlib import Path
from typing import Any

from harness import Albedo, Provider, exclusive_class, fresh_prompt, python, text

ROOT = Path(__file__).resolve().parents[3]
TITLE = "paired preview"

# Each way the page names one of its own files. It leaves what it found on
# its body for the browser test to read.
PAGE = """<!doctype html><html><head>
<link rel="stylesheet" href="./style.css"><script src="./app.js"></script>
<script type="module" src="./main.js"></script></head>
<body><img id="dot" src="img/dot (1).png">
<script>
const loaded = (image) => new Promise((done) => {
  if (image.complete && image.naturalWidth) done(image.naturalWidth);
  image.onload = () => done(image.naturalWidth);
  image.onerror = () => done(0);
});
const tasks = {
  data: fetch('./data.json').then((r) => r.json()),
  image: loaded(document.getElementById('dot')),
  later: (() => {
    const image = new Image();
    image.src = './img/dot (1).png';
    return loaded(image);
  })(),
  module: new Promise((done) =>
    addEventListener('module-ran', (event) => done(event.detail))
  ),
};
const late = new Promise((done) => setTimeout(() => done('timed out'), 15000));
const report = { origin: window.origin };
Promise.all(Object.entries(tasks).map(async ([name, task]) => {
  report[name] = await Promise.race([task, late]).catch((error) => String(error));
})).then(() => {
  report.script = window.external_ran === true;
  const bg = getComputedStyle(document.body).backgroundImage;
  report.styled = bg.startsWith('url("blob:');
  localStorage.setItem('saved', 'yes');
  document.body.dataset.report = JSON.stringify(report);
});
</script></body></html>"""

PNG = (
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAwS2O"
    "UAAAAABJRU5ErkJggg=="
)

MAKE = f"""import base64, json
made = await artifacts.create({TITLE!r}, files={{
    'index.html': PAGE,
    'app.js': 'window.external_ran = true;',
    'main.js': (
        "import {{ value }} from './lib/dep.js';\\n"
        "dispatchEvent(new CustomEvent('module-ran', {{ detail: value }}));"
    ),
    'lib/dep.js': 'export const value = 42;',
    'style.css': 'body {{ background-image: url("img/dot (1).png"); }}',
    'data.json': '{{"answer": 42}}',
    'img/dot (1).png': base64.b64decode({PNG!r}),
}})
print(json.dumps(made))
"""

# What the page saved, as the agent reads it.
READ_BACK = "import json\nprint(json.dumps(await artifacts.state({id!r})))"


@exclusive_class
class PairedArtifactTest(unittest.TestCase):
    def test_a_paired_browser_shows_an_artifact_with_its_files(self) -> None:
        made = {}

        def script(request: dict[str, Any]) -> Any:
            if fresh_prompt(request) == "make":
                return python(f"PAGE = {PAGE!r}\n" + MAKE)
            if fresh_prompt(request) == "read back":
                return python(READ_BACK.format(id=made["id"]))
            return text("done")

        provider = Provider(script)
        self.addCleanup(provider.close)
        with Albedo(provider) as app:
            session = app.session()
            app.prompt(session, "make").close()
            app.idle(session)
            with app.api("/extensions/artifacts/items") as response:
                listed = json.load(response)
            self.assertIn(TITLE, json.dumps(listed))
            made["id"] = next(
                item["id"] for item in listed["items"] if item["title"] == TITLE
            )

            def saved() -> Any:
                """The page's storage as the daemon has it."""
                app.prompt(session, "read back").close()
                app.idle(session)
                tool = [
                    entry
                    for entry in app.history(session)["items"]
                    if entry["kind"] == "tool_result"
                ][-1]
                result = next(
                    json.loads(part["value"])
                    for part in tool["content"]
                    if part["kind"] == "json" and part["field"] == "result"
                )
                self.assertEqual(result["status"], "ok", result)
                return json.loads(result["output"])

            browser = subprocess.Popen(
                ["node", str(ROOT / "test/manual/artifact-frame/paired.mjs")],
                cwd=ROOT,
                env={
                    **app.env,
                    "ALBEDO_CLI": app.env.get(
                        "ALBEDO_TEST_CLI", str(ROOT / "cli/bin/albedo")
                    ),
                    "ARTIFACT_TITLE": TITLE,
                    "ARTIFACT_HOLD": "1",
                    "CHROME": os.environ.get("CHROME", ""),
                    **{
                        name: os.environ[name]
                        for name in (
                            "SITE_ORIGIN",
                            "ARTIFACT_SHOT",
                            "BROWSER",
                            "MEASURE_FRAMES",
                            "PLAYWRIGHT_BROWSERS_PATH",
                        )
                        if name in os.environ
                    },
                },
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
            )
            self.addCleanup(browser.kill)
            assert browser.stdout and browser.stdin
            printed = []
            # paired.mjs gives up on each step within a minute, so a failure
            # ends its output.
            for line in browser.stdout:
                print(line, end="", flush=True)
                printed.append(line)
                if line.startswith("holding the page open"):
                    break
            self.assertTrue(
                printed and printed[-1].startswith("holding"), "".join(printed)
            )
            # The bridge saves the page's storage 400 ms after it changes,
            # through the open page. Wait for it, with the page still open.
            state = saved()
            deadline = time.monotonic() + 20
            while state != {"saved": "yes"} and time.monotonic() < deadline:
                time.sleep(0.5)
                state = saved()
            browser.stdin.write("\n")
            browser.stdin.flush()
            rest, _ = browser.communicate(timeout=60)
            print(rest, flush=True)
            self.assertEqual(browser.returncode, 0, "".join(printed) + rest)
            # The page's saved state reached the daemon through the browser.
            self.assertEqual(state, {"saved": "yes"})
            app.cli("pair", "disable")
