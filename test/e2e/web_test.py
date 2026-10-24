"""Managed web commands survive child failure, retain sign-in, and stop cleanly."""

import http.client
import json
import os
import re
import signal
import socket
import time
import subprocess
import unittest
import urllib.error
import urllib.parse

from harness import Albedo, alive, exclusive, wait_until
from inspect_support import Inspection


@exclusive
class WebTest(unittest.TestCase):
    def setUp(self):
        self.app = Albedo(providers={}, prepare=self.prepare).__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.manifest = self.app.home / "web.json"

    def prepare(self, app):
        dist = app.root / "web-dist"
        dist.mkdir()
        (dist / "index.html").write_text("<!doctype html><title>web fixture</title>")
        app.env["ALBEDO_WEB_DIST"] = str(dist)
        app.env["ALBEDO_NO_BROWSER"] = "1"
        app.env["ALBEDO_INSPECT"] = "1"

    def launch(self, *args):
        output = self.app.cli("web", "--no-open", *args)
        match = re.search(r"http://127\.0\.0\.1:\d+/\?key=[^\s]+", output)
        self.assertIsNotNone(match, output)
        assert match is not None
        return match[0]

    def start(self):
        return self.launch("--local", "--port", "0")

    def state(self):
        return json.loads(self.manifest.read_text())

    def request(self, link, path, *, cookie=None, headers=None):
        target = urllib.parse.urlsplit(link)
        connection = http.client.HTTPConnection(target.hostname, target.port, timeout=2)
        try:
            request_headers = dict(headers or {})
            if cookie is not None:
                request_headers["Cookie"] = cookie
            connection.request("GET", path, headers=request_headers)
            response = connection.getresponse()
            return response.status, dict(response.getheaders()), response.read()
        finally:
            connection.close()

    def sign_in(self, link):
        target = urllib.parse.urlsplit(link)
        status, headers, _ = self.request(link, target.path + "?" + target.query)
        self.assertEqual(status, 303)
        self.assertEqual(headers["Location"], "/")
        self.assertIn("HttpOnly", headers["Set-Cookie"])
        self.assertIn("SameSite=Strict", headers["Set-Cookie"])
        return headers["Set-Cookie"].split(";", 1)[0]

    def api_ready(self, link, cookie):
        try:
            status, _, body = self.request(link, "/api/server", cookie=cookie)
            return status == 200 and json.loads(body)["state"] == "ready"
        except (OSError, http.client.HTTPException):
            return False

    def child_replaced(self, pid):
        try:
            return self.state()["pid"] != pid
        except (OSError, ValueError):
            return False

    def listener_closed(self, link):
        try:
            self.request(link, "/")
            return False
        except (OSError, http.client.HTTPException):
            return True

    def test_command_exits_and_authenticated_api_remains_available(self):
        link = self.start()
        child = self.state()
        self.assertTrue(alive(child["pid"]))
        self.assertNotEqual(child["pid"], self.app.connection["pid"])
        status, _, body = self.request(link, "/")
        self.assertEqual(status, 200)
        self.assertIn(b"web fixture", body)
        status, _, body = self.request(link, "/api/server")
        self.assertEqual(status, 401)
        self.assertEqual(json.loads(body)["error"]["code"], "web_signed_out")
        cookie = self.sign_in(link)
        self.assertTrue(self.api_ready(link, cookie))
        status, _, _ = self.request(
            link, "/api/server", cookie=cookie, headers={"Origin": "https://evil.test"}
        )
        self.assertEqual(status, 403)
        self.assertEqual(self.launch(), link)
        self.assertEqual(self.state()["pid"], child["pid"])

    def test_foreground_serves_until_command_is_interrupted(self):
        process = self.app.daemon.start_cli(
            "web",
            "--foreground",
            "--no-open",
            "--local",
            "--port",
            "0",
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            wait_until(self.manifest.exists, 10, "foreground server not published")
            self.assertIsNone(process.poll())
            child = self.state()
            self.assertEqual(child["pid"], process.pid)
            link = f"http://127.0.0.1:{child['port']}"
            status, _, body = self.request(link, "/")
            self.assertEqual(status, 200)
            self.assertIn(b"web fixture", body)
            with self.app.api("/settings?group=ui") as response:
                self.assertFalse(json.load(response)["web_enabled"])
            process.send_signal(signal.SIGINT)
            process.wait(timeout=10)
            wait_until(
                lambda: not self.manifest.exists(), 10, "foreground manifest left"
            )
            self.assertTrue(self.listener_closed(link))
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=10)

    def test_killed_child_restarts_with_same_link_and_cookie(self):
        link = self.start()
        cookie = self.sign_in(link)
        child = self.state()
        os.kill(child["pid"], signal.SIGKILL)
        wait_until(
            lambda: self.child_replaced(child["pid"]), 20, "web child not replaced"
        )
        wait_until(
            lambda: self.api_ready(link, cookie), 20, "signed-in API not restored"
        )
        self.assertEqual(self.state()["port"], child["port"])
        self.assertEqual(self.launch(), link)
        self.assertEqual(self.sign_in(link), cookie)

    def test_stop_disables_web_across_daemon_restart(self):
        link = self.start()
        child = self.state()
        self.app.cli("web", "--stop")
        wait_until(lambda: not alive(child["pid"]), 10, "web child survived --stop")
        self.assertTrue(self.listener_closed(link))
        self.assertFalse(self.manifest.exists())
        self.app.restart()
        self.assertTrue(self.listener_closed(link))
        self.assertFalse(self.manifest.exists())
        restarted = self.launch()
        self.assertTrue(self.api_ready(restarted, self.sign_in(restarted)))

    def test_daemon_shutdown_stops_child_and_restart_restores_sign_in(self):
        link = self.start()
        cookie = self.sign_in(link)
        child = self.state()

        def stopped():
            wait_until(lambda: not alive(child["pid"]), 10, "web child outlived daemon")
            self.assertTrue(self.listener_closed(link))

        self.app.restart(prepare=lambda _app: stopped())
        wait_until(lambda: self.api_ready(link, cookie), 20, "web not restored at boot")
        self.assertEqual(self.launch(), link)

    def test_abrupt_daemon_exit_stops_child(self):
        link = self.start()
        child = self.state()
        os.kill(self.app.connection["pid"], signal.SIGKILL)
        wait_until(
            lambda: not alive(child["pid"]), 10, "web child outlived daemon crash"
        )
        self.assertTrue(self.listener_closed(link))
        self.assertFalse(self.manifest.exists())

    def test_invalid_settings_preserve_running_server_and_saved_configuration(self):
        link = self.start()
        cookie = self.sign_in(link)
        child = self.state()
        route = "/settings?group=ui"
        with self.app.api(route) as response:
            original = json.load(response)
            validator = response.headers["ETag"]
        self.assertTrue(original["web_enabled"])
        self.assertTrue(original["web_local"])
        for candidate in (
            {"web_port": -1, "web_local": False},
            {"web_port": 65536, "web_enabled": False},
            {"web_port": "invalid", "web_enabled": False},
            {"web_enabled": "invalid"},
            {"web_local": "invalid"},
            {"web_allow": ["not-a-network"], "web_enabled": False},
        ):
            with self.subTest(candidate=candidate):
                with self.assertRaises(urllib.error.HTTPError) as caught:
                    self.app.api(
                        route,
                        candidate,
                        method="PATCH",
                        headers={"If-Match": validator},
                    ).close()
                self.assertEqual(caught.exception.code, 400)
                with self.app.api(route) as response:
                    self.assertEqual(json.load(response), original)
                    self.assertEqual(response.headers["ETag"], validator)
                self.assertEqual(self.state()["pid"], child["pid"])
                self.assertTrue(self.api_ready(link, cookie))

    def test_switching_port_restarts_child_and_keeps_sign_in(self):
        old_link = self.start()
        cookie = self.sign_in(old_link)
        old_child = self.state()
        link = self.launch("--port", "0", "--local", "--save")
        child = self.state()
        self.assertNotEqual(child["pid"], old_child["pid"])
        self.assertNotEqual(child["port"], old_child["port"])
        self.assertFalse(alive(old_child["pid"]))
        self.assertTrue(self.listener_closed(old_link))
        self.assertTrue(self.api_ready(link, cookie))
        self.assertEqual(self.launch(), link)
        with self.app.api("/settings?group=ui") as response:
            ui = json.load(response)
        self.assertEqual(ui["web_port"], child["port"])
        self.assertTrue(ui["web_local"])
        self.assertEqual(ui["web_allow"], [])

    def failed_launch(self, *args):
        process = self.app.daemon.start_cli(
            "web", "--no-open", *args, stdout=subprocess.PIPE, stderr=subprocess.PIPE
        )
        began = time.monotonic()
        try:
            stdout, stderr = process.communicate(timeout=5)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=5)
        self.assertNotEqual(process.returncode, 0)
        self.assertLess(time.monotonic() - began, 5)
        return (stdout + stderr).decode()

    def test_busy_port_is_reported_before_enabling_web(self):
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            port = listener.getsockname()[1]
            error = self.failed_launch("--port", str(port), "--local")
            self.assertIn(f"web port {port} is in use", error)
            self.assertIn("--port", error)
            with self.app.api("/settings?group=ui") as response:
                self.assertFalse(json.load(response)["web_enabled"])

    def test_foreground_upgrade_explains_owner_and_other_port_works(self):
        process = self.app.daemon.start_cli(
            "web",
            "--foreground",
            "--no-open",
            "--local",
            "--port",
            "0",
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            wait_until(self.manifest.exists, 10, "foreground server not published")
            foreground = self.state()
            error = self.failed_launch("--port", str(foreground["port"]), "--local")
            self.assertIn(f"foreground albedo web (pid {process.pid})", error)
            self.assertIn("Ctrl-C", error)
            self.assertIn(f"kill {process.pid}", error)
            link = self.start()
            self.assertTrue(self.state()["managed"])
            self.assertTrue(self.api_ready(link, self.sign_in(link)))
            self.assertIsNone(process.poll())
        finally:
            process.terminate()
            process.wait(timeout=5)

    def test_child_start_error_is_reported_and_repeated_failure_pauses(self):
        dist = self.app.root / "web-dist"
        child_dist = self.app.root / "missing-child-dist"
        probe = Inspection(self.app)
        probe.evaluate(
            f'Call(os, putenv, ["ALBEDO_WEB_DIST", {json.dumps(str(child_dist))}]), true'
        )
        error = self.failed_launch("--local", "--port", "0")
        self.assertIn("web child exited", error)
        self.assertIn("the web client is not built", error)
        status_path = self.app.home / "web-status.json"
        wait_until(
            lambda: json.loads(status_path.read_text()).get("paused"),
            5,
            "repeated failure not paused",
        )
        probe.evaluate(
            f'Call(os, putenv, ["ALBEDO_WEB_DIST", {json.dumps(str(dist))}]), true'
        )
        link = self.launch()
        self.assertTrue(self.api_ready(link, self.sign_in(link)))

    def test_missing_cli_is_reported_once_and_pauses_until_reconcile(self):
        probe = Inspection(self.app)
        cli = json.loads(
            probe.evaluate(
                'io:put_chars(json:encode(list_to_binary(Call(os, getenv, ["ALBEDO_CLI"]))))'
            )
        )
        probe.evaluate('Call(os, unsetenv, ["ALBEDO_CLI"]), true')
        error = self.failed_launch("--local", "--port", "0")
        self.assertIn("ALBEDO_CLI is not set", error)
        status = json.loads((self.app.home / "web-status.json").read_text())
        self.assertTrue(status["paused"])
        log = (self.app.home / "daemon.log").read_text()
        self.assertEqual(log.count("web client: ALBEDO_CLI is not set"), 1)
        probe.evaluate(f'Call(os, putenv, ["ALBEDO_CLI", {json.dumps(cli)}]), true')
        link = self.launch()
        self.assertTrue(self.api_ready(link, self.sign_in(link)))

    def test_new_link_revokes_old_link_and_cookie(self):
        old_link = self.start()
        old_cookie = self.sign_in(old_link)
        old_child = self.state()
        new_link = self.launch("--new-link")
        self.assertNotEqual(self.state()["pid"], old_child["pid"])
        self.assertFalse(alive(old_child["pid"]))
        self.assertNotEqual(new_link, old_link)
        self.assertEqual(
            urllib.parse.urlsplit(new_link).netloc,
            urllib.parse.urlsplit(old_link).netloc,
        )
        status, _, _ = self.request(new_link, "/api/server", cookie=old_cookie)
        self.assertEqual(status, 401)
        old = urllib.parse.urlsplit(old_link)
        status, _, _ = self.request(new_link, old.path + "?" + old.query)
        self.assertEqual(status, 403)
        new_cookie = self.sign_in(new_link)
        self.assertTrue(self.api_ready(new_link, new_cookie))
        self.assertEqual(self.launch(), new_link)
        self.app.restart()
        wait_until(lambda: self.api_ready(new_link, new_cookie), 20, "rotated key lost")
        self.assertEqual(
            self.request(new_link, "/api/server", cookie=old_cookie)[0], 401
        )
