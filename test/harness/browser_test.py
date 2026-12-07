"""Optional Chrome scenarios exercise the CDP client against a real browser."""

import asyncio
import base64
import json
import os
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "python"))
sys.path.insert(0, str(ROOT / "test"))

from hypothesis import given, settings  # noqa: E402
from hypothesis import strategies as st  # noqa: E402

import albedo_proc  # noqa: E402
import hypothesis_profiles  # noqa: E402
from albedo_plugins.browser import (  # noqa: E402
    one,
    paths,
    pixels,
    render,
    spawn,
)
from albedo_plugins.browser.errors import (  # noqa: E402
    JavaScriptError,
    LaunchError,
    NotActionable,
    SelectionError,
)
from albedo_plugins.browser.launch import _command, _executable  # noqa: E402
from kernel_owner_support import Kernel, OwnerChannel  # noqa: E402


def chrome_installed() -> bool:
    return (
        shutil.which("chrome-headless-shell") is not None
        or shutil.which("chromium") is not None
        or shutil.which("google-chrome") is not None
        or Path("/Applications/Chromium.app/Contents/MacOS/Chromium").exists()
        or Path("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome").exists()
    )


class BrowserIntegrationTest(unittest.IsolatedAsyncioTestCase):
    """End-to-end integration tests using local Chromium if present."""

    def setUp(self) -> None:
        self.has_chrome = chrome_installed()

    async def test_spawn_navigate_observe_interact_close(self) -> None:
        if not self.has_chrome:
            self.skipTest("No Chrome or Chromium installed on this system")

        b = await spawn(headless=True)
        try:
            page = await b.new_page()
            html = (
                "data:text/html,"
                "<!doctype html>"
                "<html><head><title>Albedo Test</title></head>"
                "<body>"
                "<h1>Header</h1>"
                "<label for='name'>Name</label><input id='name' value='initial'>"
                "<button id='save' onclick='window.clicked=true'>Save</button>"
                "<label for='pick'>Pick</label>"
                "<select id='pick' onchange='window.picked=this.value'>"
                "<option value='a'>Alpha</option>"
                "<option value='b'>Beta</option>"
                "<option value='c' disabled>Gamma</option>"
                "</select>"
                "</body></html>"
            )
            await page.goto(html)

            # Observe
            obs = await page.observe()
            self.assertEqual(obs["title"], "Albedo Test")
            text = render(obs)
            self.assertIn("Header", text)
            self.assertIn("Save", text)

            # Find and One
            btn = one(obs, role="button", name="Save")
            self.assertIsNotNone(btn)
            field = one(obs, role="textbox", name="Name")
            self.assertIsNotNone(field)

            # Fill and Click
            await page.fill(field, "new value")
            self.assertEqual(
                await page.evaluate("document.querySelector('#name').value"),
                "new value",
            )

            await page.click(btn)
            self.assertTrue(await page.evaluate("window.clicked"))

            # Select takes an option's value or its label
            picker = one(obs, role="combobox", name="Pick")
            self.assertIsNotNone(picker)
            await page.select(picker, "b")
            self.assertEqual(
                await page.evaluate(
                    "[window.picked, document.querySelector('#pick').value]"
                ),
                ["b", "b"],
            )
            await page.select(picker, "Alpha")
            self.assertEqual(
                await page.evaluate("document.querySelector('#pick').value"), "a"
            )
            with self.assertRaises(NotActionable) as refused:
                await page.select(picker, "Gamma")
            self.assertEqual(refused.exception.details["found"], False)

            # A screenshot nobody gave a path goes to the cache, not the working tree
            with (
                tempfile.TemporaryDirectory() as home,
                mock.patch.dict(os.environ, {"ALBEDO_HOME": home}),
            ):
                shot = await page.screenshot()
                self.assertEqual(
                    shot.parent,
                    (Path(home) / "cache" / "browser-screenshots").resolve(),
                )
                self.assertTrue(shot.read_bytes().startswith(b"\x89PNG"))

            # Close page
            await page.close()
        finally:
            await b.close()

    async def test_prerender_takes_the_opt_in_and_the_page_follows_activation(
        self,
    ) -> None:
        if not self.has_chrome:
            self.skipTest("No Chrome or Chromium installed on this system")

        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        (Path(root.name) / "index.html").write_text(
            "<!doctype html><title>Start</title>"
            '<script type="speculationrules">'
            '{"prerender": [{"source": "list", "urls": ["/next.html"]}]}'
            "</script>"
            '<a href="/next.html">Next</a>'
        )
        (Path(root.name) / "next.html").write_text(
            "<!doctype html><title>Next</title><h1>Prerendered</h1>"
        )
        handler = partial(SimpleHTTPRequestHandler, directory=root.name)
        server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        start = f"http://127.0.0.1:{server.server_port}/index.html"

        b = await spawn(headless=True)
        try:
            outcomes = {}
            for prerender in (False, True):
                page = await b.new_page(prerender=prerender)
                await page.cdp.send("Preload.enable")
                async with page.events(
                    "Preload.prerenderStatusUpdated", enable=False
                ) as updates:
                    await page.goto(start)
                    update = await updates.next(
                        where=lambda e: e["status"] in {"Ready", "Failure"}
                    )
                outcomes[prerender] = (update["status"], update.get("prerenderStatus"))
                if prerender:
                    before = page.target_id
                    await page.click(
                        one(await page.observe(), role="link", name="Next")
                    )
                    await page.wait_for(role="heading", name="Prerendered")
                    self.assertNotEqual(page.target_id, before)
                    self.assertEqual(
                        await page.evaluate(
                            "[document.title, "
                            "performance.getEntriesByType('navigation')[0]"
                            ".activationStart > 0]"
                        ),
                        ["Next", True],
                    )
                await page.close()
            self.assertEqual(
                outcomes,
                {
                    False: ("Failure", "PrerenderingDisabledByDevTools"),
                    True: ("Ready", None),
                },
            )
        finally:
            await b.close()


# A canvas app draws its own text boxes. Typing reaches the hidden textarea
# that a click on the canvas focuses.
CANVAS = """<!doctype html><body style="margin:0;height:2000px">
<canvas width=400 height=300></canvas>
<textarea
 style="position:absolute;left:0;top:0;width:1px;height:1px;opacity:0"></textarea>
<input aria-label="Name">
<button onmouseenter="window.entered = true">Hint</button>
<script>
const area = document.querySelector('textarea');
document.querySelector('canvas').onclick = () => area.focus();
area.oninput = () => { window.drawn = area.value; };
const pen = document.querySelector('canvas').getContext('2d');
pen.fillStyle = 'red';
pen.fillRect(300, 200, 20, 20);
document.querySelector('canvas').onmousemove = e => {
    window.pointer = [e.offsetX, e.offsetY];
};
</script>"""

GESTURES = (
    "<button style='position:absolute;left:10px;top:10px;width:90px;height:40px'"
    " onclick='window.clicks=(window.clicks||0)+1'>Drag handle</button>"
    "<a href='#'>Other link</a><button>Other button</button>"
)


class PageInputTest(unittest.IsolatedAsyncioTestCase):
    """Keyboard, pointer, capture, and evaluate against a real page."""

    async def asyncSetUp(self) -> None:
        if not chrome_installed():
            self.skipTest("No Chrome or Chromium installed on this system")
        self.browser = await spawn(headless=True)
        self.addAsyncCleanup(self.browser.close)
        self.page = await self.browser.new_page()
        await self.page.goto("data:text/html," + urllib.parse.quote(CANVAS))

    async def test_type_inserts_at_the_focus_or_into_a_node(self) -> None:
        page = self.page
        await page.click((50, 50))
        await page.type("hi dawn")
        self.assertEqual(await page.evaluate("window.drawn"), "hi dawn")
        field = one(await page.observe(), role="textbox", name="Name")
        await page.type("mallow", ref=field)
        self.assertEqual(
            await page.evaluate("document.querySelector('input').value"), "mallow"
        )

    async def test_hover_moves_the_pointer_onto_a_point_or_a_node(self) -> None:
        page = self.page
        await page.hover((120, 80))
        self.assertEqual(await page.evaluate("window.pointer"), [120, 80])
        await page.hover(one(await page.observe(), role="button", name="Hint"))
        self.assertIs(await page.evaluate("window.entered"), True)

    async def test_press_repeats_a_key(self) -> None:
        page = self.page
        await page.click((50, 50))
        await page.type("hi dawn")
        await page.press("Backspace", count=5)
        self.assertEqual(await page.evaluate("window.drawn"), "hi")

    async def test_screenshot_clips_the_viewport_and_scales(self) -> None:
        page = self.page
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        # The red square sits at page (300, 200); after scrolling 100 it is at
        # viewport (300, 100), where the clip is measured.
        await page.evaluate("scrollTo(0, 100)")
        shot = await page.screenshot(
            Path(folder.name) / "clip.png", clip=(300, 100, 20, 20), scale=2
        )
        raw = shot.read_bytes()
        self.assertEqual(raw[16:24], struct.pack(">II", 40, 40))
        encoded = base64.b64encode(raw).decode()
        centre = await page.evaluate(
            "(async () => { const image = new Image();"
            f" image.src = 'data:image/png;base64,{encoded}';"
            " await image.decode();"
            " const pen = new OffscreenCanvas(40, 40).getContext('2d');"
            " pen.drawImage(image, 0, 0);"
            " return [...pen.getImageData(20, 20, 1, 1).data]; })()"
        )
        self.assertEqual(centre, [255, 0, 0, 255])

    async def test_wait_for_change_sees_a_small_change_in_a_quiet_region(
        self,
    ) -> None:
        # Draw only once the detector has measured its noise floor, so the
        # change is neither absorbed into calibration nor waited for by a sleep.
        armed = asyncio.Event()

        class Armed(pixels.ChangeDetector):
            def feed(self, frame: list[tuple[float, ...]]) -> float | None:
                fraction = super().feed(frame)
                if not self.measuring:
                    armed.set()
                return fraction

        page = self.page
        with mock.patch.object(pixels, "ChangeDetector", Armed):
            waiting = asyncio.create_task(
                page.wait_for_change((0, 0, 120, 80), timeout=15)
            )
            await asyncio.wait_for(armed.wait(), 10)
            await page.evaluate(
                "pen.fillStyle = 'blue'; pen.fillRect(40, 24, 16, 16); return true"
            )
            result = await waiting
        # 4 of the region's 150 blocks of 8 pixels.
        self.assertGreaterEqual(result["changed"], 0.02)
        self.assertLess(result["changed"], 0.1)

    async def test_evaluate_forms_clicks_and_drags(self) -> None:
        page = self.page
        await page.goto("data:text/html," + urllib.parse.quote(GESTURES))

        # An expression, a function, and a statement body all return data; a
        # runtime error is raised once, not retried as a statement body.
        self.assertEqual(await page.evaluate("1 + 2"), 3)
        self.assertEqual(await page.evaluate("() => 4"), 4)
        self.assertEqual(await page.evaluate("window.runs = 0; return 5"), 5)
        for statement in (
            "window.runs++; throw new SyntaxError('runtime')",
            "(() => { window.runs++; throw new SyntaxError('runtime'); })()",
        ):
            with self.assertRaises(JavaScriptError):
                await page.evaluate(statement)
        self.assertEqual(await page.evaluate("window.runs"), 2)

        await page.click((30, 30))
        await page.click_text("Drag handle")
        self.assertEqual(await page.evaluate("window.clicks"), 2)
        for label, found in (("missing", 0), ("Other", 2)):
            with self.assertRaises(SelectionError) as refused:
                await page.click_text(label)
            matches = refused.exception.details["matches"]
            assert isinstance(matches, list)
            self.assertEqual(len(matches), found)
        self.assertEqual(await page.evaluate("window.clicks"), 2)

        await page.evaluate("""
            window.moves = []; window.releases = 0;
            document.addEventListener('pointermove', e => {
                if (e.buttons === 1) window.moves.push([e.clientX, e.clientY]);
            });
            document.addEventListener('pointerup', () => window.releases++);
            return true;
        """)
        handle = one(await page.observe(), role="button", name="Drag handle")
        await page.drag(handle, (200, 150), steps=5)
        self.assertEqual(
            await page.evaluate("[window.moves.length, window.moves.at(-1)]"),
            [5, [200, 150]],
        )
        self.assertEqual(await page.evaluate("window.releases"), 1)
        await page.drag((200, 150), handle, steps=3)
        self.assertEqual(
            await page.evaluate("[window.moves.length, window.releases]"), [8, 2]
        )


class ScreenshotAttachTest(unittest.TestCase):
    """A screenshot attaches itself to the cell; showing it again adds none."""

    def test_a_screenshot_shown_again_attaches_once(self) -> None:
        if not chrome_installed():
            self.skipTest("No Chrome or Chromium installed on this system")
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        kernel = Kernel(["browser"], env={"ALBEDO_HOME": home.name})
        self.addCleanup(kernel.close)
        done = kernel.execute(
            "b = await browser.spawn()\n"
            "try:\n"
            "    page = await b.new_page()\n"
            "    show_image(await page.screenshot())\n"
            "finally:\n"
            "    await b.close()\n"
        )
        self.assertEqual(done["status"], "ok", done)
        self.assertEqual(len(done["images"]), 1)


WATCHED_CHILD = """
import asyncio, json, sys
from albedo_plugins.browser import launch, spawn

async def main():
    await spawn(headless=True)
    owner = next(iter(launch._LIVE))
    print(json.dumps([owner.process.pid, str(owner.profile)]), flush=True)
    await asyncio.sleep(3600)

asyncio.run(main())
"""


class WatchdogTest(unittest.TestCase):
    """A process killed outright cannot close its browser; the watchdog does."""

    def test_a_process_killed_outright_takes_its_browser_with_it(self) -> None:
        if not chrome_installed():
            self.skipTest("No Chrome or Chromium installed on this system")
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        child = subprocess.Popen(
            [sys.executable, "-c", WATCHED_CHILD],
            stdout=subprocess.PIPE,
            env={
                **os.environ,
                "ALBEDO_HOME": home.name,
                "PYTHONPATH": str(ROOT / "python"),
            },
        )
        self.addCleanup(child.wait)
        self.addCleanup(child.kill)
        assert child.stdout is not None
        self.addCleanup(child.stdout.close)
        pid, profile = json.loads(child.stdout.readline())
        # Chrome leads its own process group, renderers included.
        chrome = albedo_proc.Group(pid, albedo_proc.leader_token(pid))
        self.addCleanup(stop_group, chrome)
        # SIGKILL skips atexit; only the watchdog is left to end Chrome.
        os.kill(child.pid, signal.SIGKILL)
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline and (
            albedo_proc.current(chrome) or Path(profile).exists()
        ):
            time.sleep(0.1)
        self.assertFalse(albedo_proc.current(chrome), "Chrome outlived its owner")
        self.assertFalse(Path(profile).exists())


def stop_group(group: albedo_proc.Group) -> None:
    """Whatever a failed test leaves behind, no Chrome outlives it."""
    if albedo_proc.alive(group):
        albedo_proc.send_signal(group, signal.SIGKILL)


EXPLICIT = ("argument", "ALBEDO_BROWSER_EXECUTABLE", "PRIME_BROWSER_EXECUTABLE")
EXPLICIT += ("CHROME_PATH",)


class ExecutableDiscoveryTest(unittest.TestCase):
    """Which binary spawn() launches, from fake executables; no browser starts.

    The documented order: an explicit executable (the argument, then each
    variable in turn) wins and never falls back; a headless launch prefers
    chrome-headless-shell on PATH, then the one under the albedo home, resolved
    to its real location; otherwise Chromium or Chrome on PATH.
    """

    @settings(max_examples=hypothesis_profiles.cases(100))
    @given(
        headless=st.booleans(),
        explicit=st.lists(st.sampled_from(EXPLICIT), unique=True),
        missing=st.booleans(),
        path_shell=st.booleans(),
        home_shell=st.booleans(),
        chromium=st.booleans(),
    )
    def test_spawn_launches_the_documented_executable(
        self,
        headless: bool,
        explicit: list[str],
        missing: bool,
        path_shell: bool,
        home_shell: bool,
        chromium: bool,
    ) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            on_path, real, home = root / "bin", root / "real", root / "home"
            for folder in (on_path, real, home / "browsers"):
                folder.mkdir(parents=True)

            def executable(path: Path) -> Path:
                path.write_text("#!/bin/sh\nexit 23\n")
                path.chmod(0o755)
                return path

            chosen = {name: executable(real / name) for name in EXPLICIT}
            if path_shell:
                (on_path / "chrome-headless-shell").symlink_to(
                    executable(real / "path-shell")
                )
            if home_shell:
                (home / "browsers/chrome-headless-shell").symlink_to(
                    executable(real / "home-shell")
                )
            if chromium:
                executable(on_path / "chromium")
            # The winning explicit choice may name a file that is not there.
            winner = min(explicit, key=EXPLICIT.index, default=None)
            requested = {name: str(chosen[name]) for name in explicit}
            if winner is not None and missing:
                requested[winner] = str(root / "gone")
            env = {name: requested.get(name, "") for name in EXPLICIT[1:]}
            env |= {"PATH": str(on_path), "ALBEDO_HOME": str(home)}

            if winner is not None:
                expected: Path | None = None if missing else chosen[winner]
            elif headless and path_shell:
                expected = real / "path-shell"
            elif headless and home_shell:
                expected = real / "home-shell"
            elif chromium:
                expected = on_path / "chromium"
            else:
                expected = None
            with mock.patch.dict(os.environ, env):
                try:
                    found = _executable(requested.get("argument"), headless=headless)
                except LaunchError as error:
                    self.assertEqual(error.details["reason"], "executable_not_found")
                    if sys.platform != "darwin" or explicit:
                        self.assertIsNone(expected)
                else:
                    self.assertEqual(Path(found), expected)

    def test_a_browser_that_exits_at_startup_leaves_no_profile(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            fake = Path(directory) / "chromium"
            fake.write_text('#!/bin/sh\necho "fake browser exited" >&2\nexit 23\n')
            fake.chmod(0o755)
            with self.assertRaises(LaunchError) as refused:
                asyncio.run(spawn(executable=fake, sandbox=False, timeout=5))
        details = refused.exception.details
        self.assertEqual(
            (details["reason"], details["executable"]),
            ("process_exited", str(fake)),
        )
        self.assertIn("fake browser exited", str(details["stderr_tail"]))
        self.assertFalse(Path(str(details["profile"])).exists())


PROFILE = Path("/tmp/profile")


class LaunchCommandTest(unittest.TestCase):
    """The argv albedo hands Chrome, read without starting one."""

    def test_macos_launches_stay_out_of_the_login_keychain(self) -> None:
        # Chrome raises a blocking "Keychain Not Found" panel when it cannot
        # resolve a default keychain for its own process.
        command = _command(
            "/opt/chrome", PROFILE, headless=False, sandbox=True, args=[]
        )
        self.assertEqual("--use-mock-keychain" in command, sys.platform == "darwin")


class ScreenshotCacheTest(unittest.TestCase):
    """Default screenshots live under the albedo home and are not kept forever."""

    def test_only_old_screenshots_are_pruned(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            old, fresh, other = (
                folder / "old.png",
                folder / "fresh.png",
                folder / "n.txt",
            )
            for file in (old, fresh, other):
                file.write_bytes(b"x")
            week_ago = time.time() - paths.SCREENSHOT_TTL_SECONDS - 60
            for file in (old, other):
                os.utime(file, (week_ago, week_ago))
            paths.prune(folder)
            self.assertEqual(
                sorted(p.name for p in folder.iterdir()), ["fresh.png", "n.txt"]
            )
            paths.prune(folder / "missing")


class BookkeepingTest(unittest.TestCase):
    """The browser's own files stay out of a cell's file-change trace."""

    def test_profile_setup_leaves_no_change_in_the_cells_trace(self) -> None:
        channel = OwnerChannel(["browser"])
        self.addCleanup(channel.close)
        self.assertEqual(channel.recv()["type"], "ready")
        channel.send(
            {
                "type": "execute",
                "id": "profile",
                "code": (
                    "from albedo_plugins.browser.launch import OwnedChrome\n"
                    "OwnedChrome('profile')._release()\n"
                    "open('note.txt', 'w').write('x')\n"
                ),
            }
        )
        trace = channel.wait_for(
            lambda f: f["type"] == "trace" and f["id"] == "profile"
        )
        changed = [Path(change["path"]).name for change in trace["trace"]["changes"]]
        self.assertEqual(changed, ["note.txt"])


if __name__ == "__main__":
    unittest.main()
