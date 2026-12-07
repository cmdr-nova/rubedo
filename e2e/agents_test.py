"""Agent families: spawn, forwarding, addressing, snapshots, and routing."""

import errno
import http.client
import itertools
import json
import os
import signal
import socket
import sqlite3
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Callable, Iterator
from pathlib import Path
from typing import Any

from harness import (
    Albedo,
    Provider,
    Reply,
    alive,
    cell_result,
    exclusive,
    exclusive_class,
    fresh_prompt,
    is_note,
    latest_user,
    operation_id,
    python,
    quota_error,
    release_fifo,
    text,
    wait_until,
)
from inspect_support import Inspection


def wait_for(predicate: Callable[[], Any], timeout: float = 40) -> Any:
    return wait_until(predicate, timeout, "agent event never arrived")


REMINDER = "You have not answered your parent yet"
# A model list never fetched is waited on for 8 s (model_lists.first_wait_ms).
LISTING_WAIT_SECONDS = 8
LISTING_MARGIN_SECONDS = 1


class AgentsTests(unittest.TestCase):
    def setUp(self) -> None:
        def answer(request: dict[str, Any]) -> Reply:
            # A child reminded to answer its parent repeats what it found.
            users = [
                item["content"]
                for item in request.get("messages", [])
                if item.get("role") == "user" and isinstance(item.get("content"), str)
            ]
            user = next(
                (item for item in reversed(users) if REMINDER not in item),
                latest_user(request),
            )
            line = user.splitlines()[-2 if "</mail>" in user else -1]
            return text("answered: " + line)

        self.provider = Provider(answer)
        self.alpha = f"alpha-{self.provider.route}"
        self.beta = f"beta-{self.provider.route}"
        providers = {
            profile: {
                "extension": "openai",
                "baseUrl": self.provider.url + f"/{name}/v1",
                "apiKey": "key",
                "model": f"fixture-{name}-{self.provider.route}",
                "protocol": "chat_completions",
            }
            for profile, name in ((self.alpha, "alpha"), (self.beta, "beta"))
        }
        if self._testMethodName == (
            "test_switch_late_projection_failure_keeps_the_old_model_and_mails_parent"
        ):
            providers[self.alpha]["protocol"] = "responses"
        self.signed_out = f"signed-out-{self.provider.route}"
        if (
            self._testMethodName
            == "test_a_child_or_peer_that_needs_sign_in_tells_its_starter"
        ):
            providers[self.signed_out] = {
                "extension": "claude",
                "model": "claude-fixture",
                "protocol": "chat_completions",
            }
        if self._testMethodName == "test_a_stalled_endpoint_never_stalls_the_daemon":
            # Accepts connections and never answers, like a gateway whose host
            # is up and whose server is wedged.
            stalled = socket.create_server(("127.0.0.1", 0))
            held, self.stalled_at = [], []

            def hold() -> None:
                while True:
                    try:
                        held.append(stalled.accept()[0])
                        self.stalled_at.append(time.monotonic())
                    except OSError:
                        return

            threading.Thread(target=hold, daemon=True).start()
            self.stalled_connections = held
            self.addCleanup(lambda: [c.close() for c in held])
            self.addCleanup(stalled.close)
            providers[f"stalled-{self.provider.route}"] = {
                "extension": "openai",
                "baseUrl": f"http://127.0.0.1:{stalled.getsockname()[1]}/v1",
                "apiKey": "key",
                "model": f"fixture-stalled-{self.provider.route}",
                "protocol": "chat_completions",
            }

        # The cached catalog lists a model for the fixture endpoint that no profile
        # names.
        # models.json is daemon-wide, so only the exclusive catalog test writes it.
        def prepare(app: Albedo) -> None:
            if self._testMethodName in (
                "test_captured_subtree_deletion_blocks_new_child_admission",
                "test_close_saves_a_kernel_after_its_session_worker_dies",
            ):
                app.env["ALBEDO_INSPECT"] = "1"
                return
            (app.home / "models.json").write_text(
                json.dumps(
                    {
                        "fixture-gateway": {
                            "api": "http://127.0.0.1/v1",
                            "env": [],
                            "models": {"fixture-listed": {"id": "fixture-listed"}},
                        }
                    }
                )
            )

        catalog = (
            self._testMethodName
            == "test_generic_profile_lists_its_endpoints_catalog_models"
        )
        self.app = Albedo(
            self.provider,
            providers=providers,
            prepare=prepare
            if catalog
            or self._testMethodName
            in (
                "test_captured_subtree_deletion_blocks_new_child_admission",
                "test_close_saves_a_kernel_after_its_session_worker_dies",
            )
            else None,
        )
        self.app.__enter__()
        self.addCleanup(self.provider.close)
        self.addCleanup(self.app.__exit__, None, None, None)

    def api(self, path: str, body: Any = None, **options: Any) -> dict[str, Any]:
        with self.app.api(path, body, **options) as response:
            return json.load(response)

    def snapshot(self, session: str) -> dict[str, Any]:
        return self.api(f"/sessions/{session}?tail=0")

    def change(self, session: str, patch: dict[str, Any]) -> dict[str, Any]:
        with self.app.api(f"/sessions/{session}/configuration") as response:
            json.load(response)
            revision = response.headers["ETag"]
        return self.api(
            f"/sessions/{session}/configuration",
            patch,
            method="PATCH",
            headers={"If-Match": revision},
        )["resource"]["value"]

    def move(self, session: str, workspace: Path | str) -> dict[str, Any]:
        snapshot = self.snapshot(session)
        return self.api(
            f"/sessions/{session}/workspace",
            {
                "workspace": str(workspace),
                "family_revision": snapshot["family_revision"],
            },
            method="POST",
            headers={"If-Match": snapshot["configuration_resource"]["etag"]},
        )["session"]

    def family(self, session: str) -> list[dict[str, Any]]:
        root = self.snapshot(session)["root_id"]
        return self.api(f"/sessions?scope=all&family_id={root}")["items"]

    def asked(self, fragment: str) -> list[str]:
        return [
            content
            for record in self.provider.requests
            for item in record["request"].get(
                "messages", record["request"].get("input", [])
            )
            if item.get("role") == "user"
            for content in [item.get("content", "")]
            if isinstance(content, str) and fragment in content
        ]

    def spawn(
        self,
        parent: str,
        name: str = "coder",
        task: str = "map every wake path",
        model: str | None = None,
    ) -> dict[str, Any]:
        session = operation_id()
        body = {
            "kind": "child",
            "parent_id": parent,
            "address": name,
            "name": name,
            "initial_input_id": operation_id(),
            "task": task,
        }
        if model is not None:
            body["model"] = model
        return self.api(
            f"/sessions/{session}", body, method="PUT", headers={"If-None-Match": "*"}
        )

    def send_mail(
        self, sender: str, target: str, body: str, *, rejected: bool = False
    ) -> dict[str, Any]:
        marker = "dispatch fixture mail " + operation_id()
        answer = self.provider.script

        def dispatch(request: dict[str, Any]) -> Reply:
            if fresh_prompt(request) == marker:
                return python(
                    "import json\n"
                    f"receipt = await mail.submit({target!r}, {body!r})\n"
                    "print(json.dumps(receipt))"
                )
            return answer(request)

        self.provider.script = dispatch
        try:
            self.send(sender, marker)
            self.app.idle(sender)
        finally:
            self.provider.script = answer
        [result] = [
            entry
            for entry in self.app.history(sender)["items"]
            if entry["kind"] == "tool_result"
        ][-1:]
        execution = next(
            json.loads(part["value"])
            for part in result["content"]
            if part["kind"] == "json" and part["field"] == "result"
        )
        self.assertEqual(execution["status"], "error" if rejected else "ok", execution)
        return execution if rejected else json.loads(execution["output"])

    def execute(self, session: str, source: str) -> str:
        marker = "execute fixture python " + operation_id()
        answer = self.provider.script

        def dispatch(request: dict[str, Any]) -> Reply:
            if fresh_prompt(request) == marker:
                return python(source)
            return answer(request)

        self.provider.script = dispatch
        try:
            self.send(session, marker)
            self.app.idle(session)
        finally:
            self.provider.script = answer
        result = [
            entry
            for entry in self.app.history(session)["items"]
            if entry["kind"] == "tool_result"
        ][-1]
        execution = next(
            json.loads(part["value"])
            for part in result["content"]
            if part["kind"] == "json" and part["field"] == "result"
        )
        self.assertEqual(execution["status"], "ok", execution)
        return execution["output"]

    def send(self, session: str, message: str) -> dict[str, Any]:
        return self.api(
            f"/sessions/{session}/inputs/{operation_id()}",
            {"kind": "message", "text": message},
            method="PUT",
        )

    def listen(self) -> list[Any]:
        heard = []
        ready, stopped = threading.Event(), threading.Event()
        address = urllib.parse.urlsplit(self.app.base)
        assert address.hostname is not None
        connection = http.client.HTTPConnection(
            address.hostname, address.port, timeout=30
        )

        def consume() -> None:
            try:
                connection.request(
                    "GET",
                    "/sessions?scope=all",
                    headers={
                        "Authorization": "Bearer " + self.app.connection["token"],
                        "Accept": "text/event-stream",
                    },
                )
                with connection.getresponse() as response:
                    for raw in response:
                        if raw.startswith(b"data: "):
                            heard.extend(json.loads(raw[6:])["events"])
                            ready.set()
            except OSError, ValueError:
                if not stopped.is_set():
                    raise

        thread = threading.Thread(target=consume, daemon=True)
        thread.start()
        self.assertTrue(ready.wait(timeout=5), "collection stream did not send ready")

        def close() -> None:
            stopped.set()
            if connection.sock is not None:
                connection.sock.shutdown(socket.SHUT_RDWR)
            thread.join(timeout=2)
            connection.close()
            self.assertFalse(thread.is_alive(), "collection reader did not stop")

        self.addCleanup(close)
        return heard

    def switch(self, parent: str, child: str, model: str) -> dict[str, Any]:
        output = self.execute(
            parent,
            "import json\n"
            f"target = await agents.get({child!r})\n"
            f"print(json.dumps(await target.switch({model!r})))",
        )
        return json.loads(output)

    def test_switch_idle_child_preserves_work_and_session_defaults(self) -> None:
        parent = self.app.session()
        old_model = f"fixture-alpha-{self.provider.route}"
        new_model = f"fixture-beta-{self.provider.route}"
        child = self.spawn(parent, model=f"{self.alpha}/{old_model}")["id"]
        self.app.idle(child)
        self.app.idle(parent)
        self.execute(child, "kept_value = 41")
        self.app.idle(parent)
        result = self.switch(parent, child, new_model)
        self.assertEqual(
            result, {"model": f"{self.beta}/{new_model}", "pending": False}
        )
        self.assertEqual(self.snapshot(child)["provider_profile"], self.beta)
        self.assertEqual(self.execute(child, "print(kept_value + 1)").strip(), "42")
        routed = [r for r in self.provider.requests if r["model"] == new_model]
        self.assertTrue(routed)
        self.assertTrue(all("/beta/v1/" in r["path"] for r in routed))
        self.app.session()  # The fixture still creates on its original default.
        history = self.app.history(child)["items"]
        self.assertIn("model switched", json.dumps(history))

    def test_switch_late_projection_failure_keeps_the_old_model_and_mails_parent(
        self,
    ) -> None:
        parent = self.app.session()
        old_model = f"fixture-alpha-{self.provider.route}"
        new_model = f"fixture-beta-{self.provider.route}"
        child = self.spawn(parent, model=f"{self.alpha}/{old_model}")["id"]
        self.app.idle(child)
        self.app.idle(parent)
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        answer = self.provider.script
        marker = "receive an opaque response before the switch"

        def dispatch(request: dict[str, Any]) -> Reply:
            if request["model"] == old_model and fresh_prompt(request) == marker:
                entered.set()
                if not release.wait(timeout=30):
                    raise AssertionError("test never released opaque response")
                return Reply(
                    "text",
                    events=[
                        {"type": "response.created", "response": {"id": "opaque"}},
                        {
                            "type": "response.output_text.delta",
                            "output_index": 1,
                            "content_index": 0,
                            "delta": "kept opaque work",
                        },
                        {
                            "type": "response.completed",
                            "response": {
                                "id": "opaque",
                                "output": [
                                    {
                                        "type": "web_search_call",
                                        "id": "opaque-search",
                                        "status": "completed",
                                    },
                                    {
                                        "type": "message",
                                        "role": "assistant",
                                        "content": [
                                            {
                                                "type": "output_text",
                                                "text": "kept opaque work",
                                            }
                                        ],
                                    },
                                ],
                            },
                        },
                    ],
                )
            return answer(request)

        self.provider.script = dispatch
        self.send(child, marker)
        self.assertTrue(entered.wait(timeout=10))
        self.assertTrue(self.switch(parent, child, new_model)["pending"])
        release.set()
        self.app.idle(child)
        wait_for(lambda: self.asked("was not applied"))
        self.app.idle(parent)
        self.assertEqual(self.snapshot(child)["model"], old_model)
        self.assertNotIn("model switched", json.dumps(self.app.history(child)))
        self.assertIn("-provider", json.dumps(self.app.history(child)))
        output = self.execute(
            parent,
            f"""
try:
    await (await agents.get({child!r})).switch({new_model!r})
except AgentsError as error:
    print(str(error))
else:
    raise AssertionError('opaque history should refuse a switch immediately')
""",
        )
        self.assertIn("not portable", output)
        self.assertFalse([r for r in self.provider.requests if r["model"] == new_model])

    def test_switch_refuses_unknown_models_and_non_children_without_changes(
        self,
    ) -> None:
        parent = self.app.session()
        child = self.spawn(parent)["id"]
        unrelated = self.app.session()
        self.app.idle(child)
        self.app.idle(parent)
        before = self.snapshot(child)
        output = self.execute(
            parent,
            f"""
for target, model in [({child!r}, 'no-such-switch-model'),
                      ({child!r}, {self.beta!r} + '/no-such-switch-model'),
                      ({unrelated!r}, {before["model"]!r})]:
    try:
        await (await agents.get(target)).switch(model)
    except AgentsError as error:
        print(str(error))
    else:
        raise AssertionError('switch should have been refused')
""",
        )
        self.assertIn("not available", output)
        self.assertIn("your own children", output)
        after = self.snapshot(child)
        self.assertEqual(
            (after["provider_profile"], after["model"]),
            (before["provider_profile"], before["model"]),
        )
        self.assertNotIn("model switched", json.dumps(self.app.history(child)))

    def test_spawn_task_and_unreviewed_forward(self) -> None:
        parent = self.app.session()
        child = self.spawn(parent)
        self.assertEqual(
            (child["parent_id"], child["address"], child["depth"], child["closed"]),
            (parent, "coder", 1, False),
        )
        self.assertEqual(child["name"], "coder")
        resource = self.api(f"/sessions/{child['id']}")
        self.assertEqual(
            resource["creation"]["resolved"],
            {
                key: resource[key]
                for key in ("workspace", "provider_profile", "model", "effort")
            },
        )
        self.assertNotIn(
            child["id"], [item["id"] for item in self.api("/sessions")["items"]]
        )
        self.app.idle(child["id"])
        task = self.asked("map every wake path")[0]
        self.assertIn('kind="task"', task)
        self.assertIn(f'session="{parent}"', task)
        self.assertIn("map every wake path", task)
        forwarded = wait_for(lambda: self.asked('kind="unreviewed"'))[0]
        self.assertIn('from="coder"', forwarded)
        self.assertIn("answered: map every wake path", forwarded)
        # Asked three times to answer before it stopped; the forward is the fallback.
        self.assertEqual(len(set(self.asked(REMINDER))), 3)
        self.app.idle(parent)
        self.app.idle(child["id"])
        self.assertEqual(
            [
                item["address"]
                for item in self.api(f"/sessions?scope=all&parent_id={parent}")["items"]
            ],
            ["coder"],
        )

    def test_children_stopped_by_a_rate_limit_reach_the_parent_in_plain_words(
        self,
    ) -> None:
        answer = self.provider.script

        def limited(request: dict[str, Any]) -> Reply:
            if "hit the limit" in latest_user(request):
                message = "You exceeded your current quota " + operation_id()
                return Reply(
                    "error",
                    message,
                    status=429,
                    error_body={
                        "error": {"type": "insufficient_quota", "message": message}
                    },
                )
            return answer(request)

        self.provider.script = limited
        parent = self.app.session()
        names = ["limited-a", "limited-b", "limited-c"]
        for name in names:
            self.spawn(parent, name, task="hit the limit")
        wait_for(
            lambda: all(
                any(name in message for message in self.asked('kind="unreviewed"'))
                for name in names
            )
        )
        reports = "\n".join(self.asked('kind="unreviewed"'))
        self.assertIn("quota", reports)
        for raw in (
            "run failed",
            "HttpError",
            "insufficient_quota",
            "exceeded your current quota",
        ):
            self.assertNotIn(raw, reports)
        self.app.idle(parent)

    def test_a_child_or_peer_that_needs_sign_in_tells_its_starter(self) -> None:
        # Every Claude account of the profile asks to be signed in again, so
        # no turn can begin and no provider ever answers.
        creds = self.app.home / "creds.json"
        saved = json.loads(creds.read_text()) if creds.exists() else {}
        saved.setdefault("accounts", {})["anthropic"] = [
            {
                "type": "oauth",
                "access": "access",
                "refresh": "refresh",
                "expires": 0,
                "accountId": "signed-out",
                "_albedo_account_id": "signed-out",
                "needsSignIn": True,
            }
        ]
        creds.write_text(json.dumps(saved))
        creds.chmod(0o600)
        model = f"{self.signed_out}/claude-fixture"
        parent = self.app.session()
        # The peer's first: a letter back from the child would wake the parent
        # in the middle of the cell that starts it.
        self.execute(
            parent,
            f"await agents.start('peer task', name='needy-peer', model={model!r})",
        )
        self.spawn(parent, "needy-child", task="child task", model=model)

        def letters() -> str:
            return "\n".join(set(self.asked('kind="unreviewed"')))

        wait_for(
            lambda: all(name in letters() for name in ("needy-child", "needy-peer"))
        )
        self.app.idle(parent)
        delivered = letters()
        self.assertIn("run /login", delivered)
        # Told once: the session retries every 15 s but has nothing new to say.
        time.sleep(17)
        self.app.idle(parent)
        self.assertEqual(letters(), delivered)

    def test_a_parent_holding_a_child_failure_does_not_read_idle(self) -> None:
        answer = self.provider.script

        def limited(request: dict[str, Any]) -> Reply:
            if "hit the limit" in latest_user(request):
                return quota_error()
            return answer(request)

        self.provider.script = limited
        parent = self.app.session()
        child = self.spawn(parent, "limited", task="hit the limit")["id"]
        self.app.idle(child)
        # The failure letter waits for siblings before the parent's turn
        # starts; a parent that read idle meanwhile let callers move on early.
        self.app.idle(parent)
        self.assertTrue(self.asked('kind="unreviewed"'))

    # exclusive: saves extensions.json
    @exclusive
    def test_saved_subagent_limits_hold_for_the_next_child(self) -> None:
        settings = self.app.home / "extensions.json"
        settings.write_text(
            json.dumps({"subagents": {"maxOpenChildren": 1, "maxDepth": 1}})
        )
        parent = self.app.session()
        first = self.spawn(parent, "first")["id"]
        for under, name in ((parent, "second"), (first, "deeper")):
            with self.subTest(name=name), self.assertRaises(urllib.error.HTTPError):
                self.spawn(under, name)

        # -1 takes both caps away for the next child, past the defaults of 12
        # open children and 3 deep.
        settings.write_text(
            json.dumps({"subagents": {"maxOpenChildren": -1, "maxDepth": -1}})
        )
        self.spawn(parent, "second")
        lineage = [first]
        for depth in range(2, 5):
            child = self.spawn(lineage[-1], f"depth{depth}")
            self.assertEqual(child["depth"], depth)
            lineage.append(child["id"])
        self.assertEqual(self.snapshot(lineage[-1])["root_id"], parent)

    @exclusive
    def test_mail_attribution_and_agent_card_survive_reconnect_and_restart(
        self,
    ) -> None:
        parent = self.app.session()
        self.change(parent, {"name": "lead desk"})
        child = self.spawn(parent, task="map wake paths")["id"]
        self.app.idle(child)
        self.app.idle(parent)
        task = next(
            entry
            for entry in self.app.history(child)["items"]
            if (entry.get("mail") or {}).get("kind") == "task"
        )
        self.assertEqual(task["turn_type"], "agent")
        self.assertEqual(task["mail"]["sender_label"], "lead desk")
        self.assertEqual(task["mail"]["sender_session_id"], parent)
        self.assertEqual(
            (task["mail"]["external"], task["mail"]["answer"]), (False, False)
        )
        self.assertEqual(task["input_id"], task["mail"]["mail_id"])
        self.assertEqual(task["content"][0]["text"], "map wake paths")
        # Retrying creation must not admit the initial task twice.
        with self.assertRaises(urllib.error.HTTPError) as repeated:
            self.api(
                f"/sessions/{child}",
                {
                    "kind": "child",
                    "parent_id": parent,
                    "address": "coder",
                    "name": "coder",
                    "initial_input_id": task["input_id"],
                    "task": "map wake paths",
                },
                method="PUT",
                headers={"If-None-Match": "*"},
            )
        self.assertEqual(repeated.exception.code, 412)
        self.assertEqual(
            sum(
                entry["id"] == task["id"] for entry in self.app.history(child)["items"]
            ),
            1,
        )
        self.assertEqual(
            self.snapshot(child)["activity"]["current_request"]["text"],
            "map wake paths",
        )
        before = self.app.stream_page(child)
        answer = self.provider.script
        marker = "report bounded progress"

        def progress(request: dict[str, Any]) -> Reply:
            if fresh_prompt(request) == marker:
                return python('await agents.progress("tracing delivery")')
            return answer(request)

        self.provider.script = progress
        self.send(child, marker)
        self.app.idle(child)
        self.app.idle(parent)
        self.provider.script = answer
        self.assertEqual(
            self.snapshot(child)["activity"]["latest_progress"], "tracing delivery"
        )
        # A new subscriber sees progress in its authoritative reset snapshot.
        reset = self.app.stream_page(child)
        self.assertEqual(
            reset["snapshot"]["activity"]["latest_progress"], "tracing delivery"
        )
        receipt = self.send_mail(parent, child, "also cover replay")
        self.app.idle(child)
        self.app.idle(parent)
        activity = self.snapshot(child)["activity"]
        self.assertEqual(
            activity["current_request"],
            {"input_id": receipt["id"], "text": "also cover replay"},
        )
        self.assertIsNone(activity["latest_progress"])
        history = self.app.history(child)["items"]
        followup = next(
            entry for entry in history if entry["input_id"] == receipt["id"]
        )
        live = self.app.stream_page(child, before)
        self.assertEqual(
            [
                event["data"]["entry"]
                for event in live["events"]
                if event["type"] == "message"
                and event["data"]["entry"]["id"] == followup["id"]
            ],
            [followup],
        )
        # Peer messages remain visible but cannot replace the parent's request.
        peer = self.app.session()
        self.send_mail(peer, child, "peer observation")
        self.app.idle(child)
        self.app.idle(parent)
        self.assertEqual(
            self.snapshot(child)["activity"]["current_request"],
            activity["current_request"],
        )
        forwarded = next(
            entry
            for entry in self.app.history(parent)["items"]
            if (entry.get("mail") or {}).get("kind") == "unreviewed"
        )
        self.assertEqual(forwarded["mail"]["sender_label"], "coder")
        self.assertEqual(
            (forwarded["mail"]["external"], forwarded["mail"]["answer"]), (False, True)
        )
        self.app.restart()
        recovered = self.snapshot(child)["activity"]
        self.assertEqual(recovered["current_request"], activity["current_request"])
        self.assertIsNone(recovered["latest_progress"])
        replayed = self.app.stream_page(child)["snapshot"]["history"]["items"]
        self.assertEqual(
            next(entry for entry in replayed if entry["id"] == followup["id"]), followup
        )

    def test_spawning_or_deleting_a_child_keeps_the_parent_validator(self) -> None:
        """A family's membership is not its configuration: a client holding the
        configuration it displayed may still change the model after agents come
        and go."""
        parent = self.app.session()
        with self.app.api(f"/sessions/{parent}/configuration") as response:
            observed = response.headers["ETag"]
            response.read()
        before = self.app.family_revision(parent)
        child = self.spawn(parent)["id"]
        self.app.idle(child)
        self.app.idle(parent)
        with self.app.api(f"/sessions/{parent}/configuration") as response:
            self.assertEqual(response.headers["ETag"], observed)
            response.read()
        self.assertNotEqual(self.app.family_revision(parent), before)
        with self.app.api(
            f"/sessions/{parent}/configuration",
            {"model": "changed-model"},
            method="PATCH",
            headers={"If-Match": observed},
        ) as response:
            self.assertEqual(
                json.load(response)["resource"]["value"]["model"], "changed-model"
            )
            edited = response.headers["ETag"]
        with self.app.api(f"/sessions/{child}/configuration") as response:
            child_etag = response.headers["ETag"]
        self.api(
            f"/sessions/{child}",
            method="DELETE",
            headers={"If-Match": child_etag},
        )
        with self.app.api(f"/sessions/{parent}/configuration") as response:
            self.assertEqual(response.headers["ETag"], edited)
            self.assertEqual(json.load(response)["model"], "changed-model")

    def test_tree_snapshot_and_event_stream(self) -> None:
        parent = self.app.session()
        heard = self.listen()
        child = self.spawn(parent)["id"]
        wait_for(lambda: self.asked('kind="unreviewed"'))
        for asker in (parent, child):
            nodes = {item["id"]: item for item in self.family(asker)}
            self.assertEqual(set(nodes), {parent, child})
            self.assertEqual(
                (nodes[parent]["parent_id"], nodes[parent]["depth"]), (None, 0)
            )
            self.assertEqual(
                (
                    nodes[child]["parent_id"],
                    nodes[child]["depth"],
                    nodes[child]["address"],
                ),
                (parent, 1, "coder"),
            )
        wait_for(
            lambda: any(
                event["type"] == "invalidate" and child in event["data"]["session_ids"]
                for event in list(heard)
            )
        )
        wait_for(
            lambda: any(
                event["type"] == "activity" and event["data"]["session_id"] == child
                for event in list(heard)
            )
        )
        wait_for(
            lambda: any(
                event["type"] == "mail"
                and event["data"]["receiver_session_id"] == parent
                for event in list(heard)
            )
        )

    def test_rename_keeps_family_address_and_reports_stream_event(self) -> None:
        parent = self.app.session()
        child = self.spawn(parent)["id"]
        self.app.idle(child)
        wait_for(lambda: self.asked('kind="unreviewed"'))
        self.app.idle(parent)
        heard = self.listen()
        self.assertEqual(
            self.change(child, {"name": "  wake path\naudit "})["name"],
            "wake path audit",
        )
        self.assertEqual(
            self.change(parent, {"name": "orchestration"})["name"], "orchestration"
        )
        nodes = {item["id"]: item for item in self.family(parent)}
        self.assertEqual(
            (nodes[parent]["name"], nodes[parent]["address"]), ("orchestration", None)
        )
        self.assertEqual(
            (nodes[child]["name"], nodes[child]["address"]),
            ("wake path audit", "coder"),
        )
        wait_for(
            lambda: any(
                event["type"] == "invalidate" and child in event["data"]["session_ids"]
                for event in list(heard)
            )
        )
        self.assertEqual(self.snapshot(child)["name"], "wake path audit")
        with self.assertRaises(urllib.error.HTTPError) as caught:
            self.send("no-such-session", "cannot deliver")
        self.assertEqual(caught.exception.code, 404)
        receipt = self.send_mail(parent, "coder", "also cover schedules")
        self.assertEqual((receipt["to"], receipt["name"]), (child, "coder"))
        wait_for(lambda: self.asked("also cover schedules"))
        wait_for(
            lambda: any(
                "also cover schedules" in message
                for message in self.asked('kind="unreviewed"')
            )
        )
        self.app.idle(parent)

    def test_reply_and_external_id_mail(self) -> None:
        parent, radio = self.app.session(), self.app.session()
        child = self.spawn(parent)["id"]
        wait_for(lambda: self.asked('kind="unreviewed"'))
        self.app.idle(parent)
        self.app.idle(child)
        receipt = self.send_mail(child, "parent", "schedules covered")
        self.assertEqual(receipt["to"], parent)
        wait_for(lambda: self.asked("schedules covered"))
        self.app.idle(parent)
        failed = self.send_mail(child, "radio", "by unrelated name", rejected=True)
        self.assertIn("radio", failed["output"])
        self.assertFalse(self.asked("by unrelated name"))
        receipt = self.send_mail(child, radio, "deploy when green")
        self.assertEqual(receipt["to"], radio)
        wait_for(lambda: self.asked("deploy when green"))
        self.app.idle(radio)
        for recipient, body in (
            (parent, "schedules covered"),
            (radio, "deploy when green"),
        ):
            delivered = [
                entry
                for entry in self.app.history(recipient)["items"]
                if entry["kind"] == "user"
                and any(
                    part["kind"] == "text" and body in part["text"]
                    for part in entry["content"]
                )
            ]
            self.assertEqual(len(delivered), 1)

    def test_tree_deletion_and_renamed_workspace(self) -> None:
        parent = self.app.session()
        child = self.spawn(parent)["id"]
        self.app.idle(child)
        wait_for(lambda: self.asked('kind="unreviewed"'))
        self.app.idle(parent)
        with self.app.api(f"/sessions/{parent}/configuration") as response:
            response.read()
            revision = response.headers["ETag"]
        family = self.app.family_revision(parent)
        with self.assertRaises(urllib.error.HTTPError) as caught:
            self.api(
                f"/sessions/{parent}",
                method="DELETE",
                headers={"If-Match": revision},
            )
        self.assertEqual(caught.exception.code, 409)
        self.assertIn("child", json.load(caught.exception)["detail"])
        grandchild = self.spawn(child, "deep")["id"]
        self.app.idle(grandchild)
        wait_for(lambda: len(self.asked('kind="unreviewed"')) >= 2)
        self.app.idle(child)
        self.app.idle(parent)
        with self.assertRaises(urllib.error.HTTPError) as caught:
            self.api(
                f"/sessions/{parent}?scope=subtree&family_revision={family}",
                method="DELETE",
                headers={"If-Match": revision},
            )
        self.assertEqual(caught.exception.code, 412)
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        answer = self.provider.script

        def held(request: dict[str, Any]) -> Reply:
            if "hold subtree deletion" in latest_user(request):
                entered.set()
                release.wait(30)
                return python(
                    "from pathlib import Path\n"
                    "Path('deleted-run-executed').write_text('wrong')"
                )
            return answer(request)

        self.provider.script = held
        receipt = self.send(child, "hold subtree deletion")
        self.assertTrue(entered.wait(30))
        with self.app.api(f"/sessions/{parent}/configuration") as response:
            response.read()
            revision = response.headers["ETag"]
        family = self.app.family_revision(parent)
        outcome = self.api(
            f"/sessions/{parent}?scope=subtree&family_revision={family}",
            method="DELETE",
            headers={"If-Match": revision},
        )
        self.assertEqual(outcome["state"], "complete")
        self.assertEqual(outcome["deleted_ids"], [grandchild, child, parent])
        terminal = self.api(f"/sessions/{child}/inputs/{receipt['id']}")
        self.assertEqual(terminal["delivery"], "committed")
        self.assertEqual(terminal["turn"]["state"], "interrupted")
        self.assertIsNotNone(terminal["turn"]["ended_at"])
        release.set()
        self.assertFalse((self.app.workspace / "deleted-run-executed").exists())
        listed = [item["id"] for item in self.api("/sessions?scope=all")["items"]]
        self.assertNotIn(parent, listed)
        self.assertNotIn(child, listed)
        radio = self.app.session()
        self.change(radio, {"name": "radio desk"})
        moved = self.app.root / "moved"
        moved.mkdir()
        self.assertEqual(self.move(radio, moved)["name"], "radio desk")
        self.assertEqual(self.snapshot(radio)["name"], "radio desk")

    @exclusive
    def test_subtree_deletion_reports_the_rows_a_failed_commit_leaves(self) -> None:
        parent = self.app.session()
        failed = self.spawn(parent, "failed")["id"]
        removed = self.spawn(parent, "removed")["id"]
        for session in (failed, removed):
            self.app.idle(session)
        wait_for(lambda: self.asked('from="failed"') and self.asked('from="removed"'))
        self.app.idle(parent)
        with self.app.api(f"/sessions/{parent}/configuration") as response:
            response.read()
            revision = response.headers["ETag"]
        family = self.app.family_revision(parent)
        with sqlite3.connect(self.app.home / "albedo.sqlite") as db:
            db.execute(
                "CREATE TRIGGER fail_observed_deletion BEFORE DELETE ON sessions "
                f"WHEN OLD.id='{failed}' BEGIN SELECT RAISE(ABORT,'injected deletion "
                "failure'); END"
            )
        self.addCleanup(self._remove_deletion_failure)
        outcome = self.api(
            f"/sessions/{parent}?scope=subtree&family_revision={family}",
            method="DELETE",
            headers={"If-Match": revision},
        )
        self.assertEqual(outcome["state"], "partial")
        self.assertEqual(outcome["deleted_count"], 1)
        self.assertEqual(outcome["remaining_count"], 2)
        self.assertEqual(outcome["deleted_ids"], [removed])
        remaining = {row["id"]: row["reason"] for row in outcome["remaining"]}
        self.assertEqual(set(remaining), {parent, failed})
        self.assertTrue(all(remaining.values()))
        self.assertIn("captured child", remaining[parent]["detail"])
        self._remove_deletion_failure()
        # Reading authoritative state never resumes a partially failed deletion.
        for _ in range(2):
            self.assertEqual(
                {row["id"] for row in self.family(parent)}, {parent, failed}
            )
        with self.assertRaises(urllib.error.HTTPError) as caught:
            self.api(
                f"/sessions/{parent}?scope=subtree&family_revision={family}",
                method="DELETE",
                headers={"If-Match": revision},
            )
        self.assertEqual(caught.exception.code, 412)
        self.assertEqual({row["id"] for row in self.family(parent)}, {parent, failed})

    def _remove_deletion_failure(self) -> None:
        with sqlite3.connect(self.app.home / "albedo.sqlite") as db:
            db.execute("DROP TRIGGER IF EXISTS fail_observed_deletion")

    def test_children_follow_a_workspace_move(self) -> None:
        release = threading.Event()
        self.addCleanup(release.set)
        answer = self.provider.script
        scope = operation_id()
        held_work_title = f"held work {scope}"
        held_vent_title = f"held vent {scope}"
        probe_work_title = f"probe work {scope}"
        probe_vent_title = f"probe vent {scope}"

        def held(request: dict[str, Any]) -> Reply:
            user = latest_user(request)
            # The child's report reaches its parent as mail that quotes the
            # task. Only the task itself is the child's turn; the parent has
            # moved, and running this there would file the work a second time.
            holding = "hold this turn" in user and 'kind="task"' in user
            if holding or "probe moved child" in user:
                if request["messages"][-1].get("role") == "tool":
                    return text("workspace probe finished")
                if holding:
                    release.wait(30)
                marker, work_title, vent_title = (
                    ("old-child-cwd", held_work_title, held_vent_title)
                    if holding
                    else ("new-child-cwd", probe_work_title, probe_vent_title)
                )
                return python(
                    "import os\nfrom pathlib import Path\n"
                    f"Path({marker!r}).write_text(os.getcwd())\n"
                    f"await work.create(title={work_title!r})\n"
                    f"await paperclips.vent('workflow', 'workspace move route scope', "
                    f"title={vent_title!r})"
                )
            return answer(request)

        self.provider.script = held

        def work_titles(workspace: Path | str) -> set[str]:
            query = urllib.parse.urlencode({"workspace": str(workspace), "limit": 200})
            page = self.api(f"/extensions/work/items?{query}")
            return {item["value"]["title"] for item in page["items"]}

        def filed_vents() -> dict[str, dict[str, Any]]:
            page = self.api("/extensions/paperclips/items?limit=200")
            return {
                item["value"]["title"]: item["value"]
                for item in page["items"]
                if item["value"]["title"] in {held_vent_title, probe_vent_title}
            }

        parent = self.app.session()
        still = self.spawn(parent, "still")["id"]
        away = self.spawn(parent, "away")["id"]

        def heard() -> set[str]:
            return {
                entry["mail"]["sender_session_id"]
                for entry in self.app.history(parent)["items"]
                if entry.get("mail")
            }

        wait_for(lambda: {still, away} <= heard())
        for session in (still, away, parent):
            self.app.idle(session)
        elsewhere = Path(tempfile.mkdtemp(prefix="elsewhere-", dir=self.app.root))
        self.move(away, elsewhere)
        busy = self.spawn(parent, "busy", "hold this turn")["id"]
        wait_for(lambda: self.asked("hold this turn"))
        moved = Path(tempfile.mkdtemp(prefix="moved-", dir=self.app.root))
        self.assertEqual(self.move(parent, moved)["workspace"], str(moved))

        def workspaces() -> dict[str, str]:
            return {item["id"]: item["workspace"] for item in self.family(parent)}

        self.assertEqual(
            workspaces(),
            {
                parent: str(moved),
                still: str(moved),
                away: str(elsewhere),
                busy: str(self.app.workspace),
            },
        )
        latest = Path(tempfile.mkdtemp(prefix="latest-", dir=self.app.root))
        self.move(parent, latest)
        before_move_applied = self.app.stream_page(busy)
        release.set()
        self.app.idle(busy)
        self.assertEqual(workspaces()[busy], str(latest))
        self.assertEqual(
            (self.app.workspace / "old-child-cwd").read_text(), str(self.app.workspace)
        )
        self.assertFalse((moved / "old-child-cwd").exists())
        # The held turn's routes kept the workspace loaded when its kernel
        # booted, even though the family move was already recorded twice.
        self.assertIn(held_work_title, work_titles(self.app.workspace))
        self.assertNotIn(held_work_title, work_titles(moved))
        self.assertNotIn(held_work_title, work_titles(latest))
        vents_before = filed_vents()
        self.assertIn(held_vent_title, vents_before)
        held_vent = vents_before[held_vent_title]
        self.assertEqual(held_vent["workspace"], str(self.app.workspace))
        self.assertEqual(held_vent["session_id"], busy)
        self.send(busy, "probe moved child")
        self.app.idle(busy)
        self.assertEqual((latest / "new-child-cwd").read_text(), str(latest))
        self.assertFalse((moved / "new-child-cwd").exists())
        # After the deferred move applies, the rebuilt kernel's routes use
        # the new loaded workspace for both scoped and recorded values.
        self.assertIn(probe_work_title, work_titles(latest))
        self.assertNotIn(probe_work_title, work_titles(self.app.workspace))
        self.assertNotIn(probe_work_title, work_titles(moved))
        vents_after = filed_vents()
        self.assertIn(probe_vent_title, vents_after)
        probe_vent = vents_after[probe_vent_title]
        self.assertEqual(probe_vent["workspace"], str(latest))
        self.assertEqual(probe_vent["session_id"], busy)
        events = self.app.stream_page(busy, before_move_applied)["events"]
        notes = [
            event["data"]["text"]
            for event in events
            if event["type"] == "note" and event["data"]["origin"] == "workspace"
        ]
        self.assertTrue(
            any(
                "python variables were cleared" in note
                and "transcript is intact" in note
                for note in notes
            ),
            events,
        )

    @exclusive
    def test_failed_deferred_workspace_application_survives_restart(self) -> None:
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        answer = self.provider.script

        def held(request: dict[str, Any]) -> Reply:
            user = latest_user(request)
            if "deferred workspace hold" in user:
                entered.set()
                release.wait(30)
                return text("old turn completed")
            if "restored workspace probe" in user:
                if request["messages"][-1].get("role") == "tool":
                    return text("restored workspace completed")
                return python(
                    "import os\nfrom pathlib import Path\n"
                    "Path('restored-child-cwd').write_text(os.getcwd())"
                )
            return answer(request)

        self.provider.script = held
        parent = self.app.session()
        child = self.spawn(parent, "deferred", "deferred workspace hold")["id"]
        self.assertTrue(entered.wait(30), "child never reached provider gate")
        destination = Path(tempfile.mkdtemp(prefix="deferred-", dir=self.app.root))
        self.move(parent, destination)
        destination.rmdir()
        release.set()
        self.app.idle(child)

        def assert_pending() -> Any:
            snapshot = self.snapshot(child)
            self.assertEqual(snapshot["workspace"], str(self.app.workspace))
            change = snapshot["workspace_change"]
            self.assertEqual(change["active"], str(self.app.workspace))
            self.assertEqual(change["desired"], str(destination))
            return change["revision"]

        revision = assert_pending()
        self.app.restart(crash=True)
        self.assertEqual(assert_pending(), revision)
        destination.mkdir()
        self.send(child, "restored workspace probe")
        self.app.idle(child)
        self.assertEqual(
            (destination / "restored-child-cwd").read_text(), str(destination)
        )
        snapshot = self.snapshot(child)
        self.assertEqual(snapshot["workspace"], str(destination))
        self.assertIsNone(snapshot["workspace_change"])
        self.assertFalse((self.app.workspace / "restored-child-cwd").exists())

    def test_a_closed_child_is_not_woken_by_a_job_that_finishes_later(self) -> None:
        calls = []
        answer = self.provider.script
        # The job reads a pipe until the test closes its writing end, so it is
        # still running when the child is closed however long the steps before
        # the close take. A fixed sleep could end first on a busy machine and
        # wake the child before the close.
        release = Path(tempfile.mkdtemp()) / "release"
        os.mkfifo(release)

        def script(request: dict[str, Any]) -> Reply:
            if "job kid" not in str(request["messages"]):
                return answer(request)
            calls.append(request)
            if len(calls) == 1:
                return python(
                    f"job = run('cat', {str(release)!r})\n"
                    "await mail.submit('parent', 'reporting while the job runs')\n"
                    "print('JOB-STARTED')"
                )
            return text("waiting on the job")

        self.provider.script = script
        parent = self.app.session()
        kid = self.spawn(parent, "jobkid", "job kid")["id"]
        self.app.idle(kid)
        self.assertEqual(len(calls), 2, calls)
        self.execute(parent, f"print(await (await agents.get({kid!r})).close())")
        # Closing the child stops its jobs, so usually no reader is left. If
        # one is, opening and closing the writing end gives cat its end of
        # file, and the job finishes after the close.
        try:
            os.close(os.open(release, os.O_WRONLY | os.O_NONBLOCK))
        except OSError as error:
            if error.errno != errno.ENXIO:
                raise
        # A wake would follow the job's end within the poll interval; leave
        # it time to arrive before checking that none did.
        time.sleep(3)
        self.app.idle(kid)
        self.assertEqual(
            len(calls), 2, f"a closed child took another turn: {calls[2:][:1]!r}"
        )

    def test_qualified_and_inferred_cross_provider_models(self) -> None:
        parent = self.app.session()
        self.change(parent, {"name": "radio desk"})
        with self.assertRaises(urllib.error.HTTPError) as caught:
            self.spawn(
                parent, "missing", "should not run", f"{self.beta}/no-such-model"
            )
        self.assertEqual(caught.exception.code, 409)
        for name, model in (
            ("explicit", f"{self.beta}/fixture-beta-{self.provider.route}"),
            ("inferred", f"fixture-beta-{self.provider.route}"),
        ):
            made = self.spawn(parent, name, "cross-provider task", model)
            self.assertEqual(made["provider_profile"], self.beta)
            self.assertEqual(made["model"], f"fixture-beta-{self.provider.route}")
            self.assertEqual(made["parent_id"], parent)
            self.app.idle(made["id"])
        # Each child's requests repeat its task, so count distinct letters.
        tasks = wait_for(
            lambda: (
                set(self.asked('kind="task">\ncross-provider'))
                if len(set(self.asked('kind="task">\ncross-provider'))) == 2
                else None
            )
        )
        self.assertTrue(all('from="radio desk"' in task for task in tasks))
        self.assertGreaterEqual(
            sum("/beta/" in record["path"] for record in self.provider.requests), 2
        )

    # exclusive: writes the daemon-wide models.json catalog
    @exclusive
    def test_generic_profile_lists_its_endpoints_catalog_models(self) -> None:
        parent = self.app.session()
        made = self.spawn(
            parent, "listed", "catalog task", f"{self.beta}/fixture-listed"
        )
        self.assertEqual(
            (made["provider_profile"], made["model"]), (self.beta, "fixture-listed")
        )
        self.app.idle(made["id"])

    def test_a_stalled_endpoint_never_stalls_the_daemon(self) -> None:
        # Spawning a child lists provider models, and a generic profile asks its
        # endpoint. That ran inside the registry: an endpoint that never
        # answered held it for the whole listing, and every request waited.
        # `GET /sessions` asks the registry about each session it lists;
        # `GET /server` is the handshake every client starts with.
        parent = self.app.session()
        answered, stop = [], threading.Event()

        def probe() -> None:
            for path in itertools.cycle(["/server", "/sessions"]):
                if stop.is_set():
                    return
                try:
                    self.app.api(path).close()
                    status = 200
                except urllib.error.HTTPError as error:
                    status = error.code
                answered.append((time.monotonic(), path, status))
                time.sleep(0.05)

        prober = threading.Thread(target=probe)
        prober.start()
        try:
            # A bare model the parent's provider does not list: every profile
            # is asked, the stalled one included.
            made = self.spawn(
                parent, "scout", "scan", f"fixture-beta-{self.provider.route}"
            )
        finally:
            stop.set()
            prober.join()
        self.assertEqual(made["provider_profile"], self.beta)
        self.assertEqual([a for a in answered if a[2] != 200], [])
        # Whatever the listing held would answer no probe until its wait on
        # the stalled endpoint ended. Probes are not each bounded: a starved
        # machine pauses one for seconds, but not for the whole wait.
        asked = len(self.stalled_connections)
        self.assertGreater(asked, 0)
        listed = self.stalled_at[0]
        during = {
            path
            for at, path, _ in answered
            if listed + LISTING_MARGIN_SECONDS
            < at
            < listed + LISTING_WAIT_SECONDS - LISTING_MARGIN_SECONDS
        }
        self.assertEqual(during, {"/server", "/sessions"}, answered)
        # The endpoint's failure is remembered: the next spawn does not ask it
        # again. Counted, not timed: a spawn on a loaded machine takes seconds.
        self.spawn(parent, "scout-2", "scan", f"fixture-beta-{self.provider.route}")
        self.assertEqual(len(self.stalled_connections), asked)
        self.app.idle(made["id"])

    def test_request_to_missing_session_is_rejected(self) -> None:
        session = self.app.session()
        marker = "missing request " + operation_id()
        answer = self.provider.script

        def dispatch(request: dict[str, Any]) -> Reply:
            if fresh_prompt(request) == marker:
                return python(
                    "try:\n"
                    "    await mail.request('does-not-exist', 'body')\n"
                    "except Exception as error:\n"
                    "    print(type(error).__name__)\n"
                )
            return answer(request)

        self.provider.script = dispatch
        try:
            self.send(session, marker)
            self.app.idle(session)
        finally:
            self.provider.script = answer
        result = [
            entry
            for entry in self.app.history(session)["items"]
            if entry["kind"] == "tool_result"
        ][-1]
        execution = next(
            json.loads(part["value"])
            for part in result["content"]
            if part["kind"] == "json" and part["field"] == "result"
        )
        self.assertEqual(execution["status"], "ok", execution)
        self.assertEqual(execution["output"].strip(), "MailError")

    def test_start_peer_and_role_are_visible_in_sessions(self) -> None:
        parent = self.app.session()
        marker = "start peer " + operation_id()
        answer = self.provider.script

        def dispatch(request: dict[str, Any]) -> Reply:
            if fresh_prompt(request) == marker:
                return python(
                    "peer = await agents.start("
                    + repr("peer task")
                    + ", name="
                    + repr("peer")
                    + ", model="
                    + repr(f"{self.alpha}/fixture-alpha-{self.provider.route}")
                    + ", role="
                    + repr("research")
                    + ")\n"
                )
            return answer(request)

        self.provider.script = dispatch
        try:
            self.send(parent, marker)
            self.app.idle(parent)
        finally:
            self.provider.script = answer
        peers = [
            item
            for item in self.api("/sessions?scope=all")["items"]
            if item["name"] == "peer"
        ]
        self.assertEqual(len(peers), 1)
        peer = peers[0]
        self.assertEqual(peer["started_by"], parent)
        self.assertEqual(peer["role"], "research")
        self.app.idle(peer["id"])
        task = next(
            entry
            for entry in self.app.history(peer["id"])["items"]
            if (entry.get("mail") or {}).get("kind") == "request"
        )
        self.assertEqual(task["mail"]["sender_session_id"], parent)
        self.assertEqual(task["content"][0]["text"], "peer task")
        system = next(
            json.dumps([m for m in messages if m.get("role") == "system"])
            for record in self.provider.requests
            for messages in [record["request"].get("messages", [])]
            if any(
                m.get("role") == "user"
                and 'kind="request"' in str(m.get("content"))
                and "peer task" in str(m.get("content"))
                for m in messages
            )
        )
        self.assertIn('You are peer agent \\"peer\\"', system)
        self.assertIn(f'mail.submit(\\"{parent}\\", result)', system)
        self.execute(
            parent,
            f"await agents.set_role('verification', id={peer['id']!r})",
        )
        self.assertEqual(self.snapshot(peer["id"])["role"], "verification")

    def test_started_peer_unreviewed_forward_and_open_requests(self) -> None:
        starter = self.app.session()
        task = "peer obligation task " + operation_id()
        answer = self.provider.script
        peer_open_sent = threading.Event()
        reviewed_sent = threading.Event()

        def dispatch(request: dict[str, Any]) -> Reply:
            latest = latest_user(request)
            if peer_open_sent.is_set() and task in latest:
                return text("peer last words")
            if reviewed_sent.is_set() and "review request" in latest:
                return text("reviewed reply sent")
            if "You owe a reply to" in latest:
                return text("peer final words")
            if task in latest:
                peer_open_sent.set()
                return python(
                    "await asyncio.sleep(1)\n"
                    "opened = await mail.open()\n"
                    "assert len(opened['owed']) == 1, opened\n"
                    f"assert opened['owed'][0]['session'] == {starter!r}, opened\n"
                    "print('peer-open-ok')"
                )
            if "review request" in latest:
                reviewed_sent.set()
                return python(
                    f"await mail.submit({starter!r}, 'reviewed response')\n"
                    "print('reviewed-ok')"
                )
            return answer(request)

        self.provider.script = dispatch
        try:
            output = self.execute(
                starter,
                "peer = await agents.start("
                + repr(task)
                + ", name='worker', model="
                + repr(f"{self.alpha}/fixture-alpha-{self.provider.route}")
                + ")\n"
                # The request counts as awaiting once the peer's session has
                # taken it, which a loaded machine can take seconds to do.
                "for _ in range(1500):\n"
                "    opened = await mail.open()\n"
                "    if opened['awaiting']:\n"
                "        break\n"
                "    await asyncio.sleep(0.01)\n"
                "assert len(opened['awaiting']) == 1, opened\n"
                "assert opened['awaiting'][0]['session'] == peer.id, opened\n"
                "print(peer.id)",
            )
            peer = output.strip()
            self.app.idle(peer)
            forwarded = wait_for(lambda: self.asked('kind="unreviewed"') or None)[0]
            self.assertIn("peer final words", forwarded)
            self.assertEqual(len(self.asked("You owe a reply to")), 1)

            self.execute(starter, f"await mail.request({peer!r}, 'review request')")
            self.app.idle(peer)
            self.app.idle(starter)
            for session in (starter, peer):
                self.execute(
                    session,
                    "opened = await mail.open()\n"
                    "assert opened == {'owed': [], 'awaiting': []}, opened\n"
                    "print('open-clear')",
                )
        finally:
            self.provider.script = answer

    @exclusive
    def test_close_saves_a_kernel_after_its_session_worker_dies(self) -> None:
        parent = self.app.session()
        child = self.spawn(parent)["id"]
        self.app.idle(child)
        pid = int(
            self.execute(
                child,
                "import os\n"
                "survivor = 'saved from orphan'\n"
                "job = run('sleep', '300')\nawait job.spawning\n"
                "print(os.getpid())",
            ).strip()
        )
        probe = Inspection(self.app)
        (self.app.home / "kernels" / f"{child}.state").unlink(missing_ok=True)
        lookup = f"Call('albedo@session', live, [<<\"{child}\">>])"
        probe.evaluate(
            f"{{some, {{subject, Pid, _}}}} = {lookup}, "
            "true = Call(erlang, exit, [Pid, kill])"
        )
        wait_for(lambda: probe.evaluate(f'io:format("~p", [{lookup}])') == "none")
        self.assertTrue(alive(pid), "fixture did not retain a live orphan kernel")
        with sqlite3.connect(self.app.home / "albedo.sqlite") as db:
            kernel = db.execute(
                "SELECT kernel FROM kernel_links WHERE session=?", (child,)
            ).fetchone()[0]
        # Losing the bridge must not be mistaken for losing detached Python.
        probe.evaluate(
            "Owner = Call(erlang, apply, [fun() -> "
            "[Pid] = [P || P <- processes(), "
            f'proc_lib:get_label(P) =:= {{albedo_kernel, <<"{kernel}">>}}], '
            "Pid end, []]), true = Call(erlang, exit, [Owner, kill])"
        )
        self.assertTrue(alive(pid), "bridge loss stopped detached Python")
        self.assertIn(
            "True",
            self.execute(
                parent,
                f"child = await agents.get({child!r})\nprint(await child.close())",
            ),
        )
        self.assertFalse(alive(pid))
        self.assertEqual(
            self.execute(child, "print(survivor)").strip(), "saved from orphan"
        )

    def test_close_reconciles_a_kernel_that_has_died(self) -> None:
        parent = self.app.session()
        child = self.spawn(parent)["id"]
        self.app.idle(child)
        pid = int(
            self.execute(
                child,
                (
                    "import os\njob = run('sleep', '300')\nawait job.spawning\n"
                    "print(os.getpid())"
                ),
            ).strip()
        )
        os.kill(pid, signal.SIGKILL)
        wait_for(lambda: not alive(pid))
        self.assertIn(
            "True",
            self.execute(
                parent,
                f"child = await agents.get({child!r})\nprint(await child.close())",
            ),
        )
        self.assertTrue(self.snapshot(child)["closed"])

    def test_close_preserves_streamed_output_when_cancelling_a_turn(self) -> None:
        parent = self.app.session()
        child = self.spawn(parent)["id"]
        self.app.idle(child)
        pid = int(
            self.execute(
                child,
                "import os\njob = run('sleep', '300')\n"
                "await job.spawning\nprint(os.getpid())",
            ).strip()
        )
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)
        answer = self.provider.script
        marker = "wait for close " + operation_id()
        partial = "unfinished work that close must preserve"

        def events() -> Iterator[dict[str, Any]]:
            yield {
                "id": "close-stream",
                "choices": [
                    {"index": 0, "delta": {"role": "assistant", "content": partial}}
                ],
            }
            entered.set()
            if not release.wait(30):
                raise AssertionError("close did not release provider fixture")

        def hold(request: dict[str, Any]) -> Reply:
            if fresh_prompt(request) == marker:
                return Reply("text", events=events())
            return answer(request)

        self.provider.script = hold
        self.send(child, marker)
        self.assertTrue(entered.wait(10), "child did not reach provider")
        wait_for(lambda: partial in json.dumps(self.app.stream_page(child)))
        output = self.execute(
            parent,
            f"child = await agents.get({child!r})\nprint(await child.close())",
        )
        self.assertIn("True", output)
        self.assertFalse(alive(pid))
        release.set()
        self.app.idle(child)
        self.assertTrue(self.snapshot(child)["closed"])
        self.assertIn(partial, json.dumps(self.app.history(child)))

    def test_close_stops_a_live_kernel_and_its_background_job(self) -> None:
        parent = self.app.session()
        child = self.spawn(parent)["id"]
        self.app.idle(child)
        pids = json.loads(
            self.execute(
                child,
                "import os, json\n"
                "survivor = 'saved before close'\n"
                "job = run('sleep', '300')\n"
                "process = await job.spawning\n"
                "print(json.dumps([os.getpid(), process.pid]))",
            )
        )
        self.assertTrue(all(alive(pid) for pid in pids), pids)
        output = self.execute(
            parent,
            f"child = await agents.get({child!r})\n"
            "print(await child.close())\n"
            "print(await child.close())",
        )
        self.assertEqual(output.strip().splitlines(), ["True", "True"])
        self.assertFalse([pid for pid in pids if alive(pid)], pids)
        self.assertTrue(self.snapshot(child)["closed"])
        self.assertTrue((self.app.home / "kernels" / f"{child}.state").is_file())
        self.assertEqual(
            self.execute(child, "print(survivor)").strip(), "saved before close"
        )

    def test_close_reports_save_failure_and_can_be_repeated(self) -> None:
        parent = self.app.session()
        child = self.spawn(parent)["id"]
        self.app.idle(child)
        pid = int(
            self.execute(
                child,
                "import os\n"
                "job = run('sleep', '300')\n"
                "await job.spawning\n"
                "print(os.getpid())",
            ).strip()
        )
        target = self.app.home / "kernels" / f"{child}.state"
        target.mkdir(parents=True, exist_ok=True)
        output = self.execute(
            parent,
            f"child = await agents.get({child!r})\n"
            "try:\n"
            "    await child.close()\n"
            "    print('unexpected success')\n"
            "except Exception as error:\n"
            "    print('cleanup failed', error)",
        )
        self.assertIn("cleanup failed", output)
        self.assertTrue(self.snapshot(child)["closed"])
        self.assertTrue(alive(pid))
        target.rmdir()
        self.assertIn("True", self.execute(parent, "print(await child.close())"))
        self.assertFalse(alive(pid))

    def test_root_request_reminds_and_forwards_unreviewed(self) -> None:
        sender = self.app.session()
        recipient = self.app.session()
        body = "plain root request " + operation_id()
        answer = self.provider.script

        def dispatch(request: dict[str, Any]) -> Reply:
            if "You owe a reply to" in latest_user(request):
                return text("root final words: " + body)
            return answer(request)

        self.provider.script = dispatch
        try:
            self.execute(sender, f"await mail.request({recipient!r}, {body!r})")
            self.app.idle(recipient)
        finally:
            self.provider.script = answer
        forwarded = wait_for(lambda: self.asked('kind="unreviewed"') or None)[0]
        self.assertIn("root final words: " + body, forwarded)
        self.assertEqual(len(self.asked("You owe a reply to")), 1)

    def test_a_letter_that_needs_no_answer_ends_the_turn_quietly(self) -> None:
        sender = self.app.session()
        recipient = self.app.session()
        quiet = "nothing to answer " + operation_id()
        alias = "alias quiet " + operation_id()
        quieted = "QUIETED " + operation_id()
        answer = self.provider.script

        def dispatch(request: dict[str, Any]) -> Reply:
            last = request["messages"][-1]
            if last.get("role") == "tool" and quieted in str(last.get("content")):
                return text("")
            user = latest_user(request)
            if last.get("role") == "user" and quiet in user:
                return python(f"await end_turn('just news')\nprint({quieted!r})")
            if last.get("role") == "user" and alias in user:
                return python(f"await no_reply('alias')\nprint({quieted!r})")
            return answer(request)

        def heard(needle: str) -> list[dict[str, Any]]:
            return [
                record
                for record in self.provider.requests
                if any(
                    item.get("role") == "user" and needle in str(item.get("content"))
                    for item in record["request"].get("messages", [])
                )
            ]

        self.send(recipient, "old words")
        self.app.idle(recipient)
        self.provider.script = dispatch
        try:
            self.execute(sender, f"await mail.submit({recipient!r}, {quiet!r})")
            self.app.idle(recipient)
            # The letter alone: end_turn ends the turn after the tool step.
            self.assertEqual(len(heard(quiet)), 1)
            self.execute(sender, f"await mail.submit({recipient!r}, {alias!r})")
            self.app.idle(recipient)
            self.assertEqual(len(heard(alias)), 1)
            self.execute(sender, f"await mail.request({recipient!r}, {quiet!r})")
            self.app.idle(recipient)
            forwarded = wait_for(lambda: self.asked('kind="unreviewed"') or None)[0]
        finally:
            self.provider.script = answer
        self.assertFalse(self.asked("ended with no reply"))
        self.assertFalse(self.asked("You owe a reply to"))
        # A quiet turn owing a reply answers with its own words, not old ones.
        self.assertIn("(finished without writing anything)", forwarded)
        self.assertNotIn("answered: old words", forwarded)

    def test_steering_mail_after_end_turn_resets_quiet_state_for_next_step(
        self,
    ) -> None:
        sender = self.app.session()
        recipient = self.app.session()
        trigger = "start quiet cell " + operation_id()
        steering = "steering mail after end_turn " + operation_id()
        step1_out = "STEP1_QUIET " + operation_id()
        step2_out = "STEP2_NORMAL " + operation_id()
        final_reply = "STEP2_REPLIED " + operation_id()
        entered = self.app.root / f"entered-{operation_id()}"
        release = self.app.root / f"release-{operation_id()}"
        answer = self.provider.script

        def dispatch(request: dict[str, Any]) -> Reply:
            last = request["messages"][-1]
            if last.get("role") == "tool" and step2_out in str(last.get("content")):
                return text(final_reply)
            if last.get("role") == "user" and steering in str(last.get("content")):
                return python(f"print({step2_out!r})")
            if last.get("role") == "user" and trigger in str(last.get("content")):
                return python(
                    "import asyncio, pathlib\n"
                    "await end_turn('quiet first step')\n"
                    f"pathlib.Path({str(entered)!r}).write_text('1')\n"
                    f"while not pathlib.Path({str(release)!r}).exists():\n"
                    "    await asyncio.sleep(0.02)\n"
                    f"print({step1_out!r})"
                )
            return answer(request)

        self.provider.script = dispatch
        try:
            self.send(recipient, trigger)
            wait_for(lambda: entered.exists())
            receipt = self.send_mail(sender, recipient, steering)
            self.assertEqual(receipt["status"], "queued", receipt)
            release.write_text("go")
            snapshot = self.app.idle(recipient)
        finally:
            self.provider.script = answer

        asked = [
            record["request"]
            for record in self.provider.requests
            if any(
                item.get("role") == "user" and trigger in str(item.get("content"))
                for item in record["request"].get("messages", [])
            )
        ]
        self.assertEqual(len(asked), 3, asked)
        self.assertIn(step2_out, json.dumps(asked[2]["messages"][-1]))
        history = json.dumps(self.app.history(recipient))
        self.assertIn(step2_out, history)
        self.assertIn(final_reply, history)
        errors = [
            line["text"]
            for line in snapshot["activity"]["lines"]
            if line["kind"] == "error"
        ]
        self.assertEqual(errors, [])

    def test_crossed_request_neither_nags_nor_forwards_unreviewed(self) -> None:
        parent = self.app.session()
        child_entered = self.app.root / f"crossed-entered-{operation_id()}"
        child_release = self.app.root / f"crossed-release-{operation_id()}"
        cross_task = "cross task " + operation_id()
        cross_question = "crossed question " + operation_id()
        answer = self.provider.script

        def dispatch(request: dict[str, Any]) -> Reply:
            last = request["messages"][-1]
            user = latest_user(request)
            if last.get("role") == "tool" and "crossed-sent" in str(
                last.get("content")
            ):
                return python("await mail.submit('parent', 'done')")
            if last.get("role") == "user" and cross_task in user:
                return python(
                    "import asyncio, pathlib\n"
                    f"pathlib.Path({str(child_entered)!r}).write_text('1')\n"
                    f"while not pathlib.Path({str(child_release)!r}).exists():\n"
                    "    await asyncio.sleep(0.02)\n"
                    f"await mail.request('parent', {cross_question!r})\n"
                    "print('crossed-sent')"
                )
            if last.get("role") == "user" and cross_question in user:
                return python("await end_turn('my previous mail already answered')")
            return answer(request)

        self.provider.script = dispatch
        try:
            child = self.spawn(parent, name="crosser", task=cross_task)
            wait_for(lambda: child_entered.exists())
            receipt = self.send_mail(parent, child["id"], "already confirmed")
            self.assertEqual(receipt["status"], "queued", receipt)
            child_release.write_text("go")
            self.app.idle(child["id"])
            self.app.idle(parent)
        finally:
            self.provider.script = answer

        self.assertFalse(self.asked("You owe a reply to"))
        child_history = json.dumps(self.app.history(child["id"]))
        self.assertNotIn("finished without replying", child_history)

    def test_child_waiting_on_live_job_suppresses_reminders_and_defers_unreviewed(
        self,
    ) -> None:
        parent = self.app.session()
        gate = self.app.root / f"job-gate-{operation_id()}"
        os.mkfifo(gate)
        task = "run gated job " + operation_id()
        answer = self.provider.script

        def dispatch(request: dict[str, Any]) -> Reply:
            last = request["messages"][-1]
            user = latest_user(request)
            if last.get("role") == "tool" and "JOB_STARTED" in str(last.get("content")):
                return python("await end_turn('waiting on background job')")
            if "a background job finished" in user:
                return python("await mail.submit('parent', 'job finished cleanly')")
            if last.get("role") == "user" and task in user:
                return python(
                    f"held = run('python3', '-c', \"open({str(gate)!r}, 'rb').read("
                    '1)")\n'
                    "await asyncio.sleep(0.05)\n"
                    "print('JOB_STARTED')"
                )
            return answer(request)

        self.provider.script = dispatch
        try:
            child = self.spawn(parent, name="jobber", task=task)
            self.app.idle(child["id"])
            self.assertFalse(self.asked(REMINDER))
            self.assertFalse(self.asked('kind="unreviewed"'))
            wait_until(lambda: release_fifo(gate), 20, "job never opened fifo")
            forwarded = wait_for(lambda: self.asked("job finished cleanly") or None)
            self.assertTrue(forwarded)
            self.app.idle(child["id"])
            self.app.idle(parent)
        finally:
            self.provider.script = answer

        self.assertFalse(self.asked(REMINDER))
        self.assertFalse(self.asked('kind="unreviewed"'))


@exclusive_class
class AgentsBackgroundCellTests(unittest.TestCase):
    def setUp(self) -> None:
        def answer(request: dict[str, Any]) -> Reply:
            return text("answered: " + latest_user(request).splitlines()[-1])

        def prepare(app: Albedo) -> None:
            app.env["ALBEDO_CELL_BACKGROUND_SECONDS"] = "2"

        self.provider = Provider(answer)
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def test_child_waiting_on_backgrounded_cell_suppresses_reminders_and_defers_unreviewed(  # noqa: E501
        self,
    ) -> None:
        parent = self.app.session()
        gate = self.app.root / f"cell-gate-{operation_id()}"
        entered = self.app.root / f"cell-entered-{operation_id()}"
        task = "run long cell " + operation_id()
        answer = self.provider.script

        def dispatch(request: dict[str, Any]) -> Reply:
            last = next(m for m in reversed(request["messages"]) if not is_note(m))
            user = latest_user(request)
            if last.get("role") == "tool":
                result = cell_result(last["content"])
                if result.get("status") == "backgrounded":
                    return python("await end_turn('waiting on background cell')")
            if "background python cells finished" in user:
                return python("await mail.submit('parent', 'cell finished cleanly')")
            if last.get("role") == "user" and task in user:
                return python(
                    "import asyncio, pathlib\n"
                    f"pathlib.Path({str(entered)!r}).write_text('1')\n"
                    f"while not pathlib.Path({str(gate)!r}).exists():\n"
                    "    await asyncio.sleep(0.05)\n"
                    "print('CELL_DONE')"
                )
            return answer(request)

        self.provider.script = dispatch
        spawn_prompt = "spawn celler " + operation_id()
        old_dispatch = dispatch

        def spawn_dispatch(request: dict[str, Any]) -> Reply:
            last = next(m for m in reversed(request["messages"]) if not is_note(m))
            user = latest_user(request)
            if last.get("role") == "tool" and "SPAWNED_CELLER" in str(
                last.get("content")
            ):
                return text("spawned")
            if (
                last.get("role") == "user"
                and spawn_prompt in user
                and "<mail " not in user
            ):
                return python(
                    "models = await agents.models()\n"
                    f"child = await agents.self.spawn({task!r}, name='celler', model="
                    "models[0])\n"
                    "print('SPAWNED_CELLER')"
                )
            return old_dispatch(request)

        self.provider.script = spawn_dispatch
        try:
            self.app.prompt(parent, spawn_prompt).close()
            self.app.idle(parent)
            wait_for(lambda: entered.exists())
            with self.app.api(f"/sessions?scope=all&parent_id={parent}") as response:
                children = json.load(response)["items"]
            child_id = children[0]["id"]
            self.app.idle(child_id)
            reminders = [
                r
                for r in self.provider.requests
                if REMINDER in latest_user(r["request"])
            ]
            self.assertEqual(reminders, [])
            unreviewed = [
                r
                for r in self.provider.requests
                if 'kind="unreviewed"' in latest_user(r["request"])
            ]
            self.assertEqual(unreviewed, [])
            gate.write_text("go")
            wait_for(
                lambda: any(
                    "cell finished cleanly" in latest_user(r["request"])
                    for r in self.provider.requests
                )
            )
            self.app.idle(child_id)
            self.app.idle(parent)
        finally:
            self.provider.script = answer

        reminders = [
            r for r in self.provider.requests if REMINDER in latest_user(r["request"])
        ]
        self.assertEqual(reminders, [])
        unreviewed = [
            r
            for r in self.provider.requests
            if 'kind="unreviewed"' in latest_user(r["request"])
        ]
        self.assertEqual(unreviewed, [])
