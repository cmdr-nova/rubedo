"""Web lifecycle, sign-in, and the tailnet flag through the real CLI and daemon.

The shell's revalidation, the tailscale serve claim, and the origin and
network rules are Go tests in cli/internal/webui; these scenarios keep the
background process, its manifest, and the flags reaching them.
"""

import http.cookiejar
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import unittest
import urllib.error
import urllib.request
from pathlib import Path

from harness import ROOT, Albedo, exclusive_class

# A tailscale CLI on PATH that keeps its serve config in $FAKE_TAILSCALE, so
# --tailnet-https runs end to end without touching a real tailnet.
FAKE_TAILSCALE = """
import json, os, sys
root = os.environ["FAKE_TAILSCALE"]
path = os.path.join(root, "state.json")
with open(path) as file:
    state = json.load(file)
args = sys.argv[1:]
with open(os.path.join(root, "calls"), "a") as file:
    file.write(" ".join(args) + "\\n")
if args[:2] == ["status", "--json"]:
    print(
        json.dumps(
            {
                "BackendState": "Running",
                "Self": {"DNSName": "albedo.example.ts.net."},
                "CertDomains": state["certs"],
            }
        )
    )
elif args == ["serve", "status", "--json"]:
    print(json.dumps(state["serve"]))
elif args[:3] == ["serve", "--bg", "--https=443"]:
    root = {"Handlers": {"/": {"Proxy": args[3]}}}
    state["serve"] = {
        "TCP": {"443": {"HTTPS": True}},
        "Web": {"albedo.example.ts.net:443": root},
    }
elif args == ["serve", "--https=443", "--set-path", "/", "off"]:
    state["serve"] = {}
else:
    sys.exit("unexpected tailscale " + " ".join(args))
with open(path, "w") as file:
    json.dump(state, file)
"""


@exclusive_class
class WebTest(unittest.TestCase):
    def setUp(self) -> None:
        self.app = Albedo(providers={}).__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.addCleanup(self.app.cli, "web", "--stop")
        (self.app.workspace / "index.html").write_text("<p>web fixture</p>")
        self.app.env["ALBEDO_WEB_DIST"] = str(self.app.workspace)

    def web(self, *args: str) -> str:
        # A gateway on this computer alone opens without sign-in unless asked.
        out = self.app.cli("web", "--local", "--no-open", "--no-auth=false", *args)
        match = re.search(r"http://127\.0\.0\.1:\d+/\?key=\S+", out)
        self.assertIsNotNone(match, out)
        assert match is not None
        return match[0]

    def tailnet(self) -> Path:
        root = Path(tempfile.mkdtemp(dir=self.app.root))
        (root / "state.json").write_text(
            json.dumps({"serve": {}, "certs": ["albedo.example.ts.net"]})
        )
        script = root / "tailscale"
        script.write_text(f"#!{sys.executable}\n{FAKE_TAILSCALE}")
        script.chmod(0o755)
        self.app.env["FAKE_TAILSCALE"] = str(root)
        self.app.env["PATH"] = f"{root}{os.pathsep}{os.environ['PATH']}"
        return root

    def browser(self, link: str) -> urllib.request.OpenerDirector:
        jar = http.cookiejar.CookieJar()
        client = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))
        with client.open(link, timeout=30) as response:
            self.assertIn(b"web fixture", response.read())
        # A browser closing must not sign it out: the cookie has an expiry.
        (cookie,) = list(jar)
        self.assertIsNotNone(cookie.expires)
        return client

    def test_background_lifecycle_and_sign_in(self) -> None:
        link = self.web("--port", "0")
        client = self.browser(link)
        base = link.split("/?")[0]
        with client.open(base + "/api/server", timeout=30) as response:
            self.assertEqual(json.load(response)["state"], "ready")
        self.assertEqual(self.web(), link)
        rotated = self.web("--new-link")
        self.assertNotEqual(rotated, link)
        with self.assertRaises(urllib.error.HTTPError) as caught:
            client.open(rotated.split("/?")[0] + "/api/sessions", timeout=30)
        self.assertEqual(caught.exception.code, 401)
        client = self.browser(rotated)
        link = rotated
        base = rotated.split("/?")[0]
        self.app.cli("web", "--stop")
        with self.assertRaises(urllib.error.URLError):
            client.open(base + "/api/sessions", timeout=3)
        restarted = self.web("--port", "0")
        self.assertEqual(restarted.split("key=")[1], link.split("key=")[1])

    def test_stop_signals_nothing_that_cannot_prove_it_is_the_gateway(self) -> None:
        # A record without the gateway's secret (an older release, or a
        # listener too busy to answer the proof) may name a reused PID, so
        # --stop refuses it and leaves the process alone.
        # The process stays this test's child, so the cleanup signals it
        # through its handle and reaps it, and an exit shows in poll().
        process = subprocess.Popen(["sleep", "60"], stdout=subprocess.DEVNULL)
        self.addCleanup(process.wait)
        self.addCleanup(process.kill)
        pid = process.pid
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            port = listener.getsockname()[1]
            (self.app.home / "web.json").write_text(
                json.dumps(
                    {"pid": pid, "port": port, "url": f"http://127.0.0.1:{port}"}
                )
            )
            result = subprocess.run(
                [self.app.env.get("ALBEDO_TEST_CLI", str(ROOT / "cli/bin/albedo"))]
                + ["web", "--stop"],
                env=self.app.env,
                capture_output=True,
                timeout=45,
            )
        self.assertNotEqual(
            result.returncode, 0, "--stop signalled an unproven process"
        )
        self.assertIsNone(process.poll(), "--stop ended an unproven process")

    def test_busy_port_explains_startup_failure_without_waiting(self) -> None:
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            command = self.app.daemon.start_cli(
                "web",
                "--local",
                "--no-open",
                "--port",
                str(listener.getsockname()[1]),
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
            )
            try:
                _, err = command.communicate(timeout=10)
            finally:
                if command.poll() is None:
                    command.kill()
                    command.communicate()
            self.assertNotEqual(command.returncode, 0)
            self.assertIn("address already in use", err.decode().lower())

    def test_tailnet_https_publishes_and_stop_removes_it(self) -> None:
        root = self.tailnet()
        out = self.app.cli("web", "--tailnet-https", "--no-open", "--port", "0")
        # The fake tailnet name reaches no gateway, so it cannot prove itself
        # and its link carries no key; the direct link does.
        self.assertRegex(out, r"serving at https://albedo\.example\.ts\.net/\n")
        self.assertRegex(out, r"http://127\.0\.0\.1:\d+/\?key=")
        self.assertNotIn("http://albedo.example.ts.net", out)
        proxy = json.loads((root / "state.json").read_text())["serve"]["Web"][
            "albedo.example.ts.net:443"
        ]["Handlers"]["/"]["Proxy"]
        port = json.loads((self.app.home / "web.json").read_text())["port"]
        self.assertEqual(proxy, f"http://127.0.0.1:{port}")
        self.app.cli("web", "--stop")
        self.assertEqual(json.loads((root / "state.json").read_text())["serve"], {})
