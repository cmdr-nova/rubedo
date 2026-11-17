"""Browser discovery through the real kernel, without starting a GUI app."""

import unittest
import http.server
import json
import os
import signal
import threading
import shutil
import textwrap
import time
from pathlib import Path

from harness import Albedo, Provider, cell_result, exclusive, python, text


@exclusive
class BrowserTests(unittest.TestCase):
    def test_headless_shell_preserves_overrides_headed_launches_and_fallback(self):
        code = ""

        def script(request):
            if request["messages"][-1].get("role") == "user":
                return python(code)
            return text("done")

        def prepare(app):
            nonlocal code
            bin_dir = app.workspace / "bin"
            bin_dir.mkdir()
            chrome = bin_dir / "chromium"
            shell = bin_dir / "headless-shell"
            shell_link = app.home / "browsers/chrome-headless-shell"
            shell_link.parent.mkdir()
            shell_link.symlink_to(shell)
            for executable in (chrome, shell):
                executable.write_text(
                    '#!/bin/sh\necho "test browser exited" >&2\nexit 23\n'
                )
                executable.chmod(0o755)
            for variable in (
                "ALBEDO_BROWSER_EXECUTABLE",
                "PRIME_BROWSER_EXECUTABLE",
                "CHROME_PATH",
            ):
                app.daemon.env[variable] = ""

            code = f"""
from pathlib import Path
from albedo_plugins.browser import LaunchError
chrome = {str(chrome)!r}
shell = {str(shell)!r}
os.environ['PATH'] = {str(bin_dir)!r}
async def check(expected, **options):
    try:
        b = await browser.spawn(sandbox=False, timeout=3, **options)
    except LaunchError as error:
        assert error.details['executable'] == expected, error.to_dict()
        assert error.details['reason'] == 'process_exited', error.to_dict()
        assert 'test browser exited' in error.details['stderr_tail'], error.to_dict()
        assert not Path(error.details['profile']).exists()
    else:
        await b.close()
        raise AssertionError('test browser should exit during startup')
await check(shell)
path_shell = Path({str(bin_dir / "chrome-headless-shell")!r})
path_shell.symlink_to(chrome)
await check(chrome)
path_shell.unlink()
await check(chrome, headless=False)
await check(chrome, executable=chrome)
os.environ['ALBEDO_BROWSER_EXECUTABLE'] = chrome
await check(chrome)
del os.environ['ALBEDO_BROWSER_EXECUTABLE']
Path({str(shell_link)!r}).unlink()
await check(chrome)
try:
    await browser.spawn(executable={str(shell_link)!r}, sandbox=False)
except LaunchError as error:
    assert error.details['reason'] == 'executable_not_found', error.to_dict()
else:
    raise AssertionError('missing explicit browser must not fall back')
Path({str(app.workspace / "passed")!r}).write_text('passed')
"""

        provider = Provider(script)
        self.addCleanup(provider.close)
        with Albedo(provider, prepare=prepare) as app:
            session = app.session()
            app.prompt(session, "try the installed browsers").close()
            app.idle(session)
            self.assertTrue((app.workspace / "passed").exists(), app.history(session))


def require_chrome(test):
    if not (
        shutil.which("chromium")
        or shutil.which("google-chrome")
        or shutil.which("chrome-headless-shell")
        or Path("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome").exists()
        or Path("/Applications/Chromium.app/Contents/MacOS/Chromium").exists()
    ):
        test.skipTest("No Chrome or Chromium installed on this system")


class BrowserLifetimeTests(unittest.TestCase):
    def test_a_kernel_killed_outright_takes_its_browser_with_it(self):
        require_chrome(self)
        found = None

        def reply(request):
            if request["messages"][-1].get("role") == "user":
                return python(
                    f"""
import json
from albedo_plugins.browser import launch
b = await browser.spawn()
owner = next(iter(launch._LIVE))
Path({str(found)!r}).write_text(json.dumps(
    {{'kernel': os.getpid(), 'chrome': owner.process.pid, 'profile': str(owner.profile)}}
))
"""
                )
            return text("done")

        provider = Provider(reply)
        self.addCleanup(provider.close)
        with Albedo(provider) as app:
            found = app.workspace / "browser.json"
            session = app.session()
            app.prompt(session, "start a browser").close()
            app.idle(session)
            spawned = json.loads(found.read_text())
            # SIGKILL skips the kernel's own cleanup; only the watchdog is left.
            os.kill(spawned["kernel"], signal.SIGKILL)
            deadline = time.monotonic() + 15
            # The watchdog removes the profile once Chrome's group has ended.
            while time.monotonic() < deadline and (
                running(spawned["chrome"]) or Path(spawned["profile"]).exists()
            ):
                time.sleep(0.1)
            self.assertFalse(running(spawned["chrome"]), "Chrome outlived its kernel")
            self.assertFalse(Path(spawned["profile"]).exists())


def running(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


class BrowserGestureTests(unittest.TestCase):
    def test_gestures_and_statement_bodies_in_a_real_browser(self):
        require_chrome(self)

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                body = b"<!doctype html><title>CSP test</title>"
                self.send_response(200)
                self.send_header("Content-Type", "text/html")
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Content-Security-Policy", "script-src 'self'")
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, format, *args):
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(server.server_close)
        self.addCleanup(thread.join)
        self.addCleanup(server.shutdown)
        code = """
from albedo_plugins.browser import SelectionError, JavaScriptError
b = await browser.spawn()
try:
    page = await b.new_page()
    await page.goto('data:text/html,<button style="position:absolute;left:10px;top:10px;width:90px;height:40px" onclick="window.clicks=(window.clicks||0)+1">Drag handle</button><a href="#">Other link</a><button>Other button</button>')
    assert await page.evaluate('1 + 2') == 3
    assert await page.evaluate('() => 4') == 4
    assert await page.evaluate('window.runs = 0; return 5') == 5
    try:
        await page.evaluate("window.runs++; throw new SyntaxError('runtime')")
    except JavaScriptError:
        pass
    else:
        raise AssertionError('runtime error was swallowed')
    assert await page.evaluate('window.runs') == 1
    try:
        await page.evaluate("(() => { window.runs++; throw new SyntaxError('runtime'); })()")
    except JavaScriptError:
        pass
    else:
        raise AssertionError('expression runtime error was swallowed')
    assert await page.evaluate('window.runs') == 2
    await page.click((30, 30))
    await page.click_text('Drag handle')
    assert await page.evaluate('window.clicks') == 2
    for label in ('missing', 'Other'):
        try:
            await page.click_text(label)
        except SelectionError as error:
            assert ('found 0' if label == 'missing' else 'found 2') in str(error)
        else:
            raise AssertionError('ambiguous or missing text was clicked')
    await page.evaluate('''
        window.moves = []; window.releases = 0;
        document.addEventListener('pointermove', e => {if(e.buttons === 1) window.moves.push([e.clientX,e.clientY]);});
        document.addEventListener('pointerup', () => window.releases++);
        return true;
    ''')
    snapshot = await page.observe()
    node = browser.one(snapshot, role='button', name='Drag handle')
    await page.drag(node, (200, 150), steps=5)
    assert await page.evaluate('window.moves.length') == 5
    assert await page.evaluate('window.moves.at(-1)') == [200, 150]
    assert await page.evaluate('window.releases') == 1
    await page.drag((200, 150), node, steps=3)
    assert await page.evaluate('window.moves.length') == 8
    assert await page.evaluate('window.releases') == 2
    print('document drag: 8 held-button moves, 2 releases; clicks: 2')
    await page.goto(CSP_URL)
    try:
        await page.evaluate("new Function('return 1')()")
    except JavaScriptError as error:
        assert 'unsafe-eval' in str(error.details), error
    else:
        raise AssertionError('CSP must block Function compilation')
    assert await page.evaluate('1 + 2') == 3
    assert await page.evaluate('localStorage.clear(); return 5') == 5
    print('CSP expression and statement body passed')
finally:
    await b.close()
"""

        def reply(request):
            if request["messages"][-1].get("role") == "user":
                return python(
                    code.replace(
                        "CSP_URL", repr(f"http://127.0.0.1:{server.server_port}/")
                    )
                )
            return text("done")

        provider = Provider(reply)
        self.addCleanup(provider.close)
        with Albedo(provider) as app:
            session = app.session()
            app.prompt(session, "exercise browser gestures").close()
            app.idle(session)
            history = str(app.history(session))
            self.assertIn("CSP expression and statement body passed", history)
            self.assertIn(
                "document drag: 8 held-button moves, 2 releases; clicks: 2", history
            )


# A canvas app draws its own text boxes. Typing reaches the hidden textarea
# that a click on the canvas focuses.
CANVAS = """<!doctype html><body style="margin:0;height:2000px">
<canvas width=400 height=300></canvas>
<textarea style="position:absolute;left:0;top:0;width:1px;height:1px;opacity:0"></textarea>
<input aria-label="Name">
<button onmouseenter="window.entered = true">Hint</button>
<script>
const area = document.querySelector('textarea');
document.querySelector('canvas').onclick = () => area.focus();
area.oninput = () => { window.drawn = area.value; };
const pen = document.querySelector('canvas').getContext('2d');
pen.fillStyle = 'red';
pen.fillRect(300, 200, 20, 20);
document.querySelector('canvas').onmousemove = e => { window.pointer = [e.offsetX, e.offsetY]; };
</script>"""


# Every frame redraws random black and white noise, and the bus is a solid block.
NOISE = """<!doctype html><body style="margin:0"><canvas width=400 height=300></canvas><script>
const g = document.querySelector('canvas').getContext('2d');
const noise = g.createImageData(400, 300);
function frame() {
  const d = noise.data;
  for (let i = 0; i < d.length; i += 4) { d[i] = d[i + 1] = d[i + 2] = Math.random() < 0.5 ? 0 : 255; d[i + 3] = 255; }
  g.putImageData(noise, 0, 0);
  if (window.bus) { g.fillStyle = '#c02020'; g.fillRect(40, 40, 120, 80); }
  requestAnimationFrame(frame);
}
frame();
</script>"""

# A retro shader: a slowly swaying scene in 1-bit Bayer dither, so dither
# crawls along every edge, and the bus is a dark patch of the same dither. The
# sway moves edges a few pixels: about 5% of pixels flip, yet no 8-pixel block's
# mean moves much past the tolerance. A wider sway moves whole blocks, and its
# 6 s cycle outlasts the two seconds of calibration, so it is motion, not dither.
DITHER = """<!doctype html><body style="margin:0"><canvas width=400 height=300></canvas><script>
const gl = document.querySelector('canvas').getContext('webgl');
const shader = (kind, source) => { const s = gl.createShader(kind); gl.shaderSource(s, source); gl.compileShader(s); return s; };
const program = gl.createProgram();
gl.attachShader(program, shader(gl.VERTEX_SHADER, 'attribute vec2 p; void main() { gl_Position = vec4(p, 0, 1); }'));
gl.attachShader(program, shader(gl.FRAGMENT_SHADER, `precision highp float;
uniform float t; uniform float bus;
float bayer(vec2 p) {
  int x = int(mod(p.x, 4.0)), y = int(mod(p.y, 4.0)); int i = x + y * 4; float v = 0.0;
  if (i == 0) v = 0.0; else if (i == 1) v = 8.0; else if (i == 2) v = 2.0; else if (i == 3) v = 10.0;
  else if (i == 4) v = 12.0; else if (i == 5) v = 4.0; else if (i == 6) v = 14.0; else if (i == 7) v = 6.0;
  else if (i == 8) v = 3.0; else if (i == 9) v = 11.0; else if (i == 10) v = 1.0; else if (i == 11) v = 9.0;
  else if (i == 12) v = 15.0; else if (i == 13) v = 7.0; else if (i == 14) v = 13.0; else v = 5.0;
  return (v + 0.5) / 16.0;
}
void main() {
  vec2 p = gl_FragCoord.xy;
  float v = 0.5 + 0.4 * sin(p.x * 0.03 + 0.2 * sin(t * 4.0)) * cos(p.y * 0.025 + 0.2 * sin(t * 3.0));
  if (bus > 0.5 && p.x > 40.0 && p.x < 160.0 && p.y > 180.0 && p.y < 260.0) v = 0.1;
  gl_FragColor = vec4(vec3(v > bayer(p) ? 1.0 : 0.0), 1.0);
}`));
gl.linkProgram(program); gl.useProgram(program);
gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer());
gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 3, -1, -1, 3]), gl.STATIC_DRAW);
gl.enableVertexAttribArray(0); gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);
const t = gl.getUniformLocation(program, 't'), bus = gl.getUniformLocation(program, 'bus');
function frame(now) { gl.uniform1f(t, now / 1000); gl.uniform1f(bus, window.bus ? 1 : 0); gl.drawArrays(gl.TRIANGLES, 0, 3); requestAnimationFrame(frame); }
requestAnimationFrame(frame);
</script>"""

# Each frame lights a fresh 10% of the blocks, so some always flicker that
# calibration never saw: a noise floor of about 6%.
TWINKLE = """<!doctype html><body style="margin:0"><canvas width=400 height=300></canvas><script>
const g = document.querySelector('canvas').getContext('2d');
function frame() {
  g.fillStyle = 'black'; g.fillRect(0, 0, 400, 300); g.fillStyle = 'white';
  for (let i = 0; i < 190; i++) g.fillRect(8 * Math.floor(Math.random() * 50), 8 * Math.floor(Math.random() * 37), 8, 8);
  if (window.bus) g.fillRect(40, 40, 160, 120);
  requestAnimationFrame(frame);
}
frame();
</script>"""

# The bus covers 8% of the region (16% on TWINKLE). The wait must outlast the
# noise, then end. Calibration is 8 captures, and a loaded machine can take
# 0.4 s for each, so every change below waits 8 s to land after it.
BUS_ARRIVES = """
waiting = asyncio.create_task(page.wait_for_change((0, 0, 400, 300), timeout=30))
await asyncio.sleep(8)
assert not waiting.done(), waiting
await page.evaluate('window.bus = true; return true')
result = await waiting
"""


class BrowserCanvasTests(unittest.TestCase):
    def browse(self, code, html=CANVAS):
        """Run code against a fresh page on html; it prints 'passed' when done."""
        require_chrome(self)
        cell = f"""
import urllib.parse
b = await browser.spawn()
try:
    page = await b.new_page()
    await page.goto('data:text/html,' + urllib.parse.quote({html!r}))
{textwrap.indent(code, "    ")}
    print('passed')
finally:
    await b.close()
"""

        sent = []

        def reply(request):
            # An image the cell attached arrives as a user message after it.
            if not any(m.get("role") == "tool" for m in request["messages"]):
                return python(cell)
            sent.append(request)
            return text("done")

        provider = Provider(reply)
        self.addCleanup(provider.close)
        with Albedo(provider) as app:
            session = app.session()
            app.prompt(session, "drive the canvas").close()
            app.idle(session)
        [tool] = [m for m in sent[0]["messages"] if m.get("role") == "tool"]
        result = cell_result(tool["content"])
        self.assertEqual(
            (result["status"], result["output"]), ("ok", "passed\n"), result
        )
        return sent[0]

    def test_type_inserts_at_the_focus_or_into_a_node(self):
        self.browse("""
await page.click((50, 50))
await page.type('hi dawn')
assert await page.evaluate('window.drawn') == 'hi dawn'
field = browser.one(await page.observe(), role='textbox', name='Name')
await page.type('mallow', ref=field)
assert await page.evaluate("document.querySelector('input').value") == 'mallow'
""")

    def test_hover_moves_the_pointer_onto_a_point_or_a_node(self):
        self.browse("""
await page.hover((120, 80))
assert await page.evaluate('window.pointer') == [120, 80]
await page.hover(browser.one(await page.observe(), role='button', name='Hint'))
assert await page.evaluate('window.entered') is True
""")

    def test_press_repeats_a_key(self):
        self.browse("""
await page.click((50, 50))
await page.type('hi dawn')
await page.press('Backspace', count=5)
assert await page.evaluate('window.drawn') == 'hi'
""")

    def test_screenshot_clips_the_viewport_and_scales(self):
        self.browse("""
import struct
await page.evaluate('scrollTo(0, 100)')
shot = await page.screenshot(clip=(300, 100, 20, 20), scale=2)
assert shot.read_bytes()[16:24] == struct.pack('>II', 40, 40)
centre = await page.evaluate(
    "(async () => { const image = new Image();"
    f" image.src = 'data:image/png;base64,{base64.b64encode(shot.read_bytes()).decode()}';"
    " await image.decode(); const pen = new OffscreenCanvas(40, 40).getContext('2d');"
    " pen.drawImage(image, 0, 0); return [...pen.getImageData(20, 20, 1, 1).data]; })()"
)
assert centre == [255, 0, 0, 255], centre
""")

    def test_wait_for_change_waits_through_random_noise_for_the_bus(self):
        self.browse(BUS_ARRIVES, NOISE)

    def test_wait_for_change_waits_through_ordered_dither_for_the_bus(self):
        self.browse(BUS_ARRIVES, DITHER)

    def test_wait_for_change_counts_min_change_above_the_noise_floor(self):
        self.browse(
            BUS_ARRIVES + "assert result['noise_floor'] >= 0.03, result\n", TWINKLE
        )

    def test_wait_for_change_sees_a_small_change_in_a_quiet_region(self):
        self.browse("""
waiting = asyncio.create_task(page.wait_for_change((0, 0, 120, 80), timeout=30))
await asyncio.sleep(8)
await page.evaluate("pen.fillStyle = 'blue'; pen.fillRect(40, 24, 16, 16); return true")
result = await waiting
assert 0.02 <= result['changed'] < 0.1, result
""")

    def test_wait_for_change_holds_to_min_change_and_says_what_it_saw(self):
        self.browse("""
import re
from albedo_plugins.browser import WaitTimeout
async def half(min_change, timeout):
    waiting = asyncio.create_task(page.wait_for_change((0, 0, 160, 80), min_change=min_change, timeout=timeout))
    await asyncio.sleep(8)
    await page.evaluate("pen.fillStyle = 'blue'; pen.fillRect(0, 0, 80, 80); return true")
    try:
        return await waiting
    finally:
        await page.evaluate('pen.clearRect(0, 0, 160, 80); return true')
try:
    await half(0.6, 11)
except WaitTimeout as error:
    message = 'max change 50.0%, noise floor 0.0%, wanted 60.0%'
    assert message in str(error), error
else:
    raise AssertionError('half the region met min_change=0.6')
result = await half(0.4, 30)
assert result['changed'] == 0.5, result
""")

    def test_a_screenshot_shown_again_attaches_once(self):
        request = self.browse("""
notice = str(show_image(await page.screenshot()))
assert notice.startswith('already attached'), notice
""")
        images = json.dumps(request["messages"]).count("data:image/png;base64,")
        self.assertEqual(images, 1)
