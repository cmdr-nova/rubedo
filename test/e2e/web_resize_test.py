"""Artifact iframes must not swallow window resize movement or release events."""

import json
import re
import subprocess
import sys
import unittest

from harness import Albedo, Provider, ROOT, exclusive, python, text
from e2e.browser_test import require_chrome


@exclusive
class WebResizeTest(unittest.IsolatedAsyncioTestCase):
    async def test_preview_shrinks_and_releases_over_iframes(self):
        require_chrome(self)
        sys.path.insert(0, str(ROOT / "priv" / "python"))
        from albedo_plugins.browser import spawn

        html = """<!doctype html><html><head></head><body>
            <h1>Markdown preview</h1>
            <button onclick="this.textContent='clicked'">Try interaction</button>
            <div style="height:2000px;background:linear-gradient(#bbc,#eed)"></div>
            </body></html>"""
        provider = Provider(
            lambda request: (
                python(f"await artifacts.create('preview', {html!r})")
                if request["messages"][-1].get("role") == "user"
                else text("done")
            )
        )
        self.addCleanup(provider.close)
        with Albedo(provider) as app:
            session = app.session()
            app.prompt(session, "make a preview").close()
            app.idle(session)
            with app.api(f"/extensions/artifacts/items?session={session}") as response:
                (artifact,) = json.load(response)["items"]

            dist = app.workspace / "web-dist"
            subprocess.run(
                [
                    "npm",
                    "--prefix",
                    str(ROOT / "web"),
                    "run",
                    "build",
                    "--",
                    "--outDir",
                    str(dist),
                ],
                check=True,
                capture_output=True,
                timeout=120,
            )
            app.env["ALBEDO_WEB_DIST"] = str(dist)
            self.addCleanup(app.cli, "web", "--stop")
            out = app.cli("web", "--local", "--no-open", "--port", "0")
            match = re.search(r"http://127\.0\.0\.1:\d+/\?key=\S+", out)
            self.assertIsNotNone(match, out)
            assert match is not None
            board = {
                "nodes": [
                    {
                        "id": name,
                        "type": "artifact",
                        "position": {"x": x, "y": 40},
                        "width": 600,
                        "height": 600,
                        "data": {
                            "artifact": artifact["id"],
                            "sessionId": session,
                            "version": None,
                            "latest": 1,
                        },
                    }
                    for name, x in [("preview", 40), ("neighbor", 720)]
                ],
                "viewport": {"x": 0, "y": 0, "zoom": 1},
            }
            boards = {
                "entries": [{"id": "resize-test", "name": "resize", "open": True}],
                "active": "resize-test",
            }
            browser = await spawn()
            try:
                page = await browser.new_page()
                await page.cdp.send(
                    "Emulation.setDeviceMetricsOverride",
                    {
                        "width": 1800,
                        "height": 1000,
                        "deviceScaleFactor": 1,
                        "mobile": False,
                    },
                )
                await page.cdp.send(
                    "Page.addScriptToEvaluateOnNewDocument",
                    {
                        "source": f"localStorage.setItem('albedo.boards.v1', {json.dumps(json.dumps(boards))});"
                        f"localStorage.setItem('albedo.board.v2:resize-test', {json.dumps(json.dumps(board))});"
                    },
                )
                await page.goto(match[0])
                await page.evaluate("""async () => {
                    const deadline = performance.now() + 10000;
                    while (document.querySelectorAll('iframe.loaded').length !== 2) {
                        if (performance.now() > deadline) throw new Error('previews did not load');
                        await new Promise(resolve => setTimeout(resolve, 20));
                    }
                }""")
                rect = await page.evaluate("""() => {
                    const r = document.querySelector('[data-id="preview"]').getBoundingClientRect();
                    return {x:r.x, y:r.y, width:r.width, height:r.height};
                }""")
                # Shrink from an edge: without shielding, the pointer enters
                # the sandbox and movement/mouseup cannot reach the resizer.
                await page.drag(
                    (rect["x"] + rect["width"], rect["y"] + 200),
                    (rect["x"] + rect["width"] - 160, rect["y"] + 200),
                    steps=12,
                )
                width = await page.evaluate(
                    "document.querySelector('[data-id=preview]').getBoundingClientRect().width"
                )
                self.assertEqual(width, 440)
                await page.drag(
                    (rect["x"] + 200, rect["y"] + rect["height"]),
                    (rect["x"] + 200, rect["y"] + rect["height"] - 180),
                    steps=12,
                )
                size = await page.evaluate("""() => {
                    const r = document.querySelector('[data-id="preview"]').getBoundingClientRect();
                    return [r.width, r.height];
                }""")
                self.assertEqual(size, [440, 420])
                # Even an unmoved resize must shield every preview, not just
                # its own frame. Release over another window must restore both.
                x, y = rect["x"] + 440, rect["y"] + 200
                await page.cdp.send(
                    "Input.dispatchMouseEvent",
                    {
                        "type": "mousePressed",
                        "x": x,
                        "y": y,
                        "button": "left",
                        "buttons": 1,
                        "clickCount": 1,
                    },
                )
                self.assertTrue(
                    await page.evaluate("""() =>
                    [...document.querySelectorAll('iframe')].every(f => getComputedStyle(f).pointerEvents === 'none')
                """)
                )
                await page.cdp.send(
                    "Input.dispatchMouseEvent",
                    {
                        "type": "mouseReleased",
                        "x": rect["x"] + 800,
                        "y": y,
                        "button": "left",
                        "buttons": 0,
                        "clickCount": 1,
                    },
                )
                self.assertTrue(
                    await page.evaluate("""() =>
                    [...document.querySelectorAll('iframe')].every(f => getComputedStyle(f).pointerEvents !== 'none')
                """)
                )
                snapshot = await page.observe()
                button = next(
                    node
                    for node in snapshot["nodes"]
                    if node.get("role") == "button"
                    and node.get("name") == "Try interaction"
                )
                await page.click(button)
                snapshot = await page.observe()
                self.assertTrue(
                    any(node.get("name") == "clicked" for node in snapshot["nodes"])
                )
            finally:
                await browser.close()
