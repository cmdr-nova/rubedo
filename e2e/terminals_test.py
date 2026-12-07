"""One interactive pseudo-terminal through its WebSocket: a real PTY the daemon
spawns, its input, resize, signal, scrollback on reconnect, restart, and
delete."""

import json
import time
import unittest
import urllib.request
from typing import Any

from _ws_support import WebSocketClient
from harness import Albedo


class TerminalWebSocket(WebSocketClient):
    def __init__(
        self, app: Albedo, terminal_id: str, timeout: float = 20, **params: Any
    ) -> None:
        super().__init__(
            app,
            f"/terminals/{terminal_id}",
            timeout=timeout,
            params=params,
        )

    def receive_frame(
        self, timeout: float | None = 10, max_frame_bytes: int | None = None
    ) -> tuple[int, bytes]:
        return super().receive_frame(timeout=timeout, max_frame_bytes=max_frame_bytes)


class TerminalsTest(unittest.TestCase):
    def setUp(self) -> None:
        self.app = Albedo(providers={}).__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def test_terminal_session_io_and_lifecycle(self) -> None:
        tid = "term-test-1"
        ws = TerminalWebSocket(self.app, tid, cols=80, rows=24, shell="/bin/sh")
        self.addCleanup(ws.close)

        # 1. Expect initial ready frame (text)
        opcode, payload = ws.receive_frame()
        self.assertEqual(opcode, 1)
        ready = json.loads(payload.decode("utf-8"))
        self.assertEqual(ready["type"], "ready", f"terminal returned error: {ready}")
        self.assertEqual(ready["id"], tid)
        self.assertEqual(ready["cols"], 80)
        self.assertEqual(ready["rows"], 24)
        self.assertEqual(ready["state"], "running")
        self.assertEqual(ready["history"], 0)

        # 2. Send command to PTY
        ws.send_bytes(b"echo ALBEDO_TERM_OK\r\n")

        # 3. Read output frames until our string appears
        output = bytearray()
        deadline = time.monotonic() + 10.0
        while time.monotonic() < deadline:
            opcode, chunk = ws.receive_frame()
            if opcode == 2:
                output.extend(chunk)
                if b"ALBEDO_TERM_OK" in output:
                    break
        self.assertIn(b"ALBEDO_TERM_OK", output)

        # 4. Test resize command
        ws.send_text(type="resize", cols=100, rows=30)
        ws.send_bytes(b"stty size\r\n")
        deadline = time.monotonic() + 10.0
        size_output = bytearray()
        while time.monotonic() < deadline:
            opcode, chunk = ws.receive_frame()
            if opcode == 2:
                size_output.extend(chunk)
                if b"30 100" in size_output:
                    break
        self.assertIn(b"30 100", size_output)

        # 5. Test signal (SIGINT stops running cat)
        ws.send_bytes(b"cat\r\n")
        time.sleep(0.05)
        ws.send_text(type="signal", signal="SIGINT")
        ws.send_bytes(b"echo AFTER_SIGINT\r\n")
        deadline = time.monotonic() + 10.0
        sig_output = bytearray()
        while time.monotonic() < deadline:
            opcode, chunk = ws.receive_frame()
            if opcode == 2:
                sig_output.extend(chunk)
                if b"AFTER_SIGINT" in sig_output:
                    break
        self.assertIn(b"AFTER_SIGINT", sig_output)
        ws.close()

        # 6. Reconnect to the same terminal: scrollback history should be preserved
        ws2 = TerminalWebSocket(self.app, tid, shell="/bin/sh")
        self.addCleanup(ws2.close)
        opcode, payload = ws2.receive_frame()
        self.assertEqual(opcode, 1)
        ready2 = json.loads(payload.decode("utf-8"))
        self.assertEqual(ready2["id"], tid)

        # Following frame is binary history, as long as ready said, so the
        # client can tell it from live output and not answer its old queries.
        opcode, history = ws2.receive_frame()
        self.assertEqual(opcode, 2)
        self.assertIn(b"ALBEDO_TERM_OK", history)
        self.assertEqual(ready2["history"], len(history))

        # 7. Test in-stream restart
        observer = TerminalWebSocket(self.app, tid, shell="/bin/sh")
        self.addCleanup(observer.close)
        self.assertEqual(observer.receive_frame()[0], 1)
        self.assertEqual(observer.receive_frame()[0], 2)

        ws2.send_text(type="restart", cols=80, rows=24)
        while True:
            opcode, payload = ws2.receive_frame()
            if opcode == 1:
                break
        restarted = json.loads(payload.decode("utf-8"))
        self.assertEqual(restarted["type"], "ready")
        self.assertEqual(restarted["id"], tid)

        while True:
            opcode, payload = observer.receive_frame()
            if opcode == 1:
                observer_event = json.loads(payload.decode("utf-8"))
                break
        self.assertEqual(observer_event["type"], "closed")
        ws2.close()

        # 8. Explicit delete endpoint
        req = urllib.request.Request(
            f"{self.app.base}/terminals/{tid}",
            headers={"Authorization": f"Bearer {self.app.connection['token']}"},
            method="DELETE",
        )
        with urllib.request.urlopen(req, timeout=5) as resp:
            self.assertEqual(resp.status, 200)
            res = json.load(resp)
            self.assertEqual(res["closed"], tid)

        # 9. Connecting after deletion gives fresh terminal with no old history
        ws3 = TerminalWebSocket(self.app, tid, shell="/bin/sh")
        self.addCleanup(ws3.close)
        opcode, payload = ws3.receive_frame()
        self.assertEqual(opcode, 1)
        ready3 = json.loads(payload.decode("utf-8"))
        self.assertEqual(ready3["type"], "ready")
        ws3.send_bytes(b"echo FRESH_AFTER_DELETE\r\n")
        fresh_out = bytearray()
        deadline = time.monotonic() + 10.0
        while time.monotonic() < deadline:
            opcode, chunk = ws3.receive_frame()
            if opcode == 2:
                fresh_out.extend(chunk)
                if b"FRESH_AFTER_DELETE" in fresh_out:
                    break
        self.assertIn(b"FRESH_AFTER_DELETE", fresh_out)
        self.assertNotIn(b"AFTER_SIGINT", fresh_out)
        ws3.close()


if __name__ == "__main__":
    unittest.main()
