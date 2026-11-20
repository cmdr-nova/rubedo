"""A session's name: the model may choose one, the person's own always wins.

The model's name is the session's title, kept apart from the person's so that
a refusal, an etag and the generated title all behave as the docs say; only a
daemon, its storage and a kernel's `commands` object show all of that at once.
"""

import json
import threading
import unittest
from urllib.error import HTTPError

from fake_provider import error, title_input
from harness import (
    Albedo,
    Provider,
    cell_output,
    exclusive,
    latest_user,
    operation_id,
    python,
    text,
    wait_until,
)


def tool_output(request):
    """What the cell the model just ran printed."""
    last = request["messages"][-1]
    return cell_output(last["content"]) if last.get("role") == "tool" else None


class _NamingCase(unittest.TestCase):
    def snapshot(self, app, session):
        with app.api(f"/sessions/{session}?tail=0") as response:
            return json.load(response)

    def shown(self, app, session):
        snap = self.snapshot(app, session)
        return snap["name"], snap["automatic_name"]

    def turn(self, app, session, prompt):
        app.prompt(session, prompt).close()
        app.idle(session)

    def configuration(self, app, session):
        with app.api(f"/sessions/{session}/configuration") as response:
            json.load(response)
            return response.headers["ETag"]

    def patch_config(self, app, session, body, etag=None):
        app.patch_session(session, body, etag=etag)

    def retitle(self, app, session):
        with app.api(f"/sessions/{session}/title-generation", {}) as response:
            return json.load(response)


class SessionNameTests(_NamingCase):
    def setUp(self):
        self.outputs = []

        def script(request):
            output = tool_output(request)
            if output is not None:
                self.outputs.append(output)
                return text("done")
            prompt = latest_user(request)
            if "name it" in prompt:
                return python(
                    "print(await commands.rename('apple pie recipe'))\n"
                    "print(await commands.rename('apple pie recipe'))"
                )
            if "start the agents" in prompt:
                return python(
                    "models = await agents.models()\n"
                    "await agents.self.spawn('child task rename', name='scout', model=models[0])\n"
                    "await agents.start('peer task rename', 'helper', models[0])\n"
                )
            if "task rename" in prompt:
                return python(
                    "print(await commands.rename())\n"
                    "try:\n"
                    "    await commands.rename('mine')\n"
                    "except CommandsError as error:\n"
                    "    print('REFUSED', error)"
                )
            if "who named" in prompt:
                return python("print(await commands.rename())")
            if prompt == "keep this name":
                return python("print(await commands.rename('keep this name'))")
            if "long name" in prompt or "blank name" in prompt:
                name = "'x' * 81" if "long" in prompt else "'   '"
                return python(
                    "try:\n"
                    f"    await commands.rename({name})\n"
                    "except CommandsError as error:\n"
                    "    print('REFUSED', error)"
                )
            if "rename again" in prompt:
                return python(
                    "try:\n"
                    "    await commands.rename('model again')\n"
                    "except CommandsError as error:\n"
                    "    print('REFUSED', error)"
                )
            return text("ok")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)

    def test_the_model_names_a_session_and_the_person_outranks_it(self):
        with Albedo(self.provider) as app:
            session = app.session()
            etag = self.configuration(app, session)

            self.turn(app, session, "tell me about apples")
            self.assertEqual(self.shown(app, session)[0], "tell me about apples")
            self.assertIn("commands.rename", json.dumps(self.provider.requests[0]))
            self.turn(app, session, "who named this")
            self.assertIn("'source': 'automatic'", self.outputs[-1])

            self.turn(app, session, "name it please")
            named, again = self.outputs[-1].split("\n")[:2]
            self.assertIn("'source': 'model'", named)
            self.assertIn("apple pie recipe", again)
            self.assertEqual(self.shown(app, session), ("apple pie recipe",) * 2)

            self.turn(app, session, "now bananas")
            self.assertEqual(self.shown(app, session)[0], "apple pie recipe")

            self.assertEqual(self.configuration(app, session), etag)
            self.turn(app, session, "who named this")
            self.assertIn("'source': 'model'", self.outputs[-1])

            self.patch_config(app, session, {"name": "My name"}, etag)
            self.assertEqual(self.shown(app, session)[0], "My name")
            self.turn(app, session, "rename again")
            self.assertIn("REFUSED", self.outputs[-1])
            self.assertIn("My name", self.outputs[-1])
            self.assertEqual(self.shown(app, session)[0], "My name")
            self.turn(app, session, "who named this")
            self.assertIn("'source': 'user'", self.outputs[-1])

            self.patch_config(app, session, {"name": None})
            self.assertEqual(self.shown(app, session)[0], "apple pie recipe")

    def test_choosing_the_message_fallback_as_a_name_stops_following_messages(self):
        with Albedo(self.provider) as app:
            session = app.session()
            self.turn(app, session, "keep this name")
            self.turn(app, session, "a different message")
            self.assertEqual(self.shown(app, session), ("keep this name",) * 2)
            self.turn(app, session, "who named this")
            self.assertIn("'source': 'model'", self.outputs[-1])

    def test_an_agent_is_named_by_whoever_started_it_not_by_the_user(self):
        with Albedo(self.provider) as app:
            session = app.session()
            self.turn(app, session, "start the agents")
            wait_until(
                lambda: sum("REFUSED" in out for out in self.outputs) >= 2,
                30,
                f"the child and the peer never answered: {self.outputs}",
            )
            for output in (o for o in self.outputs if "REFUSED" in o):
                self.assertIn("'source': 'agent'", output)
                self.assertIn("whoever started it", output)
                self.assertNotIn("the user named", output)

    def test_a_name_must_be_a_few_words(self):
        with Albedo(self.provider) as app:
            session = app.session()
            self.turn(app, session, "tell me about pears")
            self.turn(app, session, "try a long name")
            self.assertIn("REFUSED", self.outputs[-1])
            self.assertIn("under 80 characters", self.outputs[-1])
            self.turn(app, session, "try a blank name")
            self.assertIn("REFUSED", self.outputs[-1])
            self.assertIn("needs some words", self.outputs[-1])
            # Refused names leave the automatic title following the messages.
            self.assertEqual(self.shown(app, session)[0], "try a blank name")


class GeneratedTitleTests(_NamingCase):
    def gated_provider(
        self, title="Fix upload retries", script=lambda _: text("Main answer")
    ):
        started, release = threading.Event(), threading.Event()
        provider = Provider(script)
        self.addCleanup(provider.close)
        self.addCleanup(release.set)

        def reply(request):
            started.set()
            # The test holds the title open across its own waits (a turn
            # whose cell boots a kernel under load can take most of `idle`'s
            # 30 s), and its cleanup always releases it, so the gate needs
            # no deadline of its own.
            release.wait()
            return text(title)

        provider.title_script = reply
        return provider, started, release

    def settle_title(self, app, session, provider):
        provider.title_script = lambda request: error(400, "fixture settled")

        def settled():
            try:
                self.retitle(app, session)
                return True
            except HTTPError as exc:
                exc.close()
                if exc.code != 409:
                    raise
                return False

        wait_until(settled, 10, "title job did not settle")

    def test_title_runs_alongside_the_answer_and_updates_after_it(self):
        provider, started, release = self.gated_provider("Fix upload retries")
        with Albedo(provider) as app:
            session = app.session()
            app.prompt(session, "Fix the upload retry bug").close()
            self.assertTrue(started.wait(10), "title generation did not start")
            app.idle(session)
            self.assertEqual(
                self.snapshot(app, session)["name"], "Fix the upload retry bug"
            )
            self.assertTrue(provider.requests, "the main request waited for the title")
            release.set()
            wait_until(
                lambda: self.snapshot(app, session)["name"] == "Fix upload retries",
                10,
                "generated title missing",
            )
            self.assertEqual(len(provider.title_requests), 1)
            self.turn(app, session, "Also handle timeouts")
            self.assertEqual(len(provider.title_requests), 1)

    def test_newer_manual_and_model_names_win_over_pending_titles(self):
        for manual in [True, False]:
            with self.subTest(manual=manual):
                provider, started, release = self.gated_provider(
                    "Stale name",
                    lambda req: (
                        text("ok")
                        if manual or tool_output(req) is not None
                        else python("await commands.rename('Model name')")
                    ),
                )
                with Albedo(provider) as app:
                    session = app.session()
                    app.prompt(session, "Help with upload retries").close()
                    self.assertTrue(started.wait(10))
                    if manual:
                        self.patch_config(app, session, {"name": "My name"})
                    app.idle(session)
                    release.set()
                    self.assertEqual(len(provider.title_requests), 1)
                    self.settle_title(app, session, provider)
                    self.assertEqual(
                        self.snapshot(app, session)["name"],
                        "My name" if manual else "Model name",
                    )

    def test_title_generation_tracks_naming_intent_not_configuration_values(self):
        cases = [
            ([{"name": None}], "Explain upload retries"),
            ([{"name": "Mine"}, {"name": None}], "Explain upload retries"),
            ([{"preferences": {"archived": True}}], "New title"),
        ]
        for patches, expected in cases:
            with self.subTest(patches=patches):
                provider, started, release = self.gated_provider("New title")
                with Albedo(provider) as app:
                    session = app.session()
                    app.prompt(session, "Explain upload retries").close()
                    self.assertTrue(started.wait(10))
                    app.idle(session)
                    for patch in patches:
                        self.patch_config(app, session, patch)
                    with self.assertRaises(HTTPError) as busy:
                        self.retitle(app, session)
                    self.assertEqual(busy.exception.code, 409)
                    release.set()
                    self.settle_title(app, session, provider)
                    self.assertEqual(self.snapshot(app, session)["name"], expected)

    def test_retitle_uses_conversation_and_preserves_the_name_on_failure(self):
        provider, started, release = self.gated_provider(
            "Uploader backoff",
            lambda _: text("Use exponential backoff for the uploader."),
        )
        provider.title_script = lambda request: error(400, "initial attempt fails")
        with Albedo(provider) as app:
            session = app.session()
            self.turn(app, session, "Fix upload retries")
            self.turn(app, session, "Include jitter")
            wait_until(
                lambda: len(provider.title_requests) == 1,
                5,
                "automatic title request missing",
            )
            stale_etag = self.configuration(app, session)
            self.patch_config(app, session, {"name": "Manual"})
            manual_etag = self.configuration(app, session)
            for body in ({"retitle": True}, {"retitle": True, "name": "Mixed"}):
                with self.assertRaises(HTTPError) as patch_err:
                    app.patch_session(session, body)
                self.assertEqual(patch_err.exception.code, 400)
                patch_err.exception.close()
            with self.assertRaises(HTTPError) as body_err:
                app.api(f"/sessions/{session}/title-generation", {"name": "Mixed"})
            self.assertEqual(body_err.exception.code, 400)
            body_err.exception.close()

            def gated_retitle(request):
                started.set()
                # Released by the test or its cleanup; see gated_provider.
                release.wait()
                return text("Uploader backoff")

            provider.title_script = gated_retitle
            with app.api(
                f"/sessions/{session}/title-generation",
                {},
                headers={"If-Match": stale_etag},
            ) as response:
                self.assertEqual(response.status, 200)
                self.assertIn("message", json.load(response))
            self.assertTrue(started.wait(10), "retitle did not start")
            self.assertEqual(self.snapshot(app, session)["name"], "Manual")
            self.assertEqual(self.configuration(app, session), manual_etag)
            release.set()
            wait_until(
                lambda: self.snapshot(app, session)["name"] == "Uploader backoff",
                10,
                "regenerated title missing",
            )
            sent = json.dumps(provider.title_requests[-1])
            self.assertIn("Include jitter", sent)
            self.assertIn("exponential backoff", sent)
            saved_etag = self.configuration(app, session)
            self.assertNotEqual(saved_etag, manual_etag)
            provider.title_script = lambda request: error(400, "title unavailable")
            self.retitle(app, session)
            self.settle_title(app, session, provider)
            self.assertEqual(self.snapshot(app, session)["name"], "Uploader backoff")
            self.assertEqual(self.configuration(app, session), saved_etag)

    def test_title_sees_the_typed_skill_mention_without_its_instructions(self):
        provider = Provider(lambda _: text("ok"))
        self.addCleanup(provider.close)
        provider.title_script = lambda request: text("Review the uploader")
        with Albedo(provider) as app:
            skill = app.workspace / ".agents/skills/review"
            skill.mkdir(parents=True)
            (skill / "SKILL.md").write_text(
                "---\nname: review\ndescription: Review code.\n---\nPRIVATE_SKILL_INSTRUCTIONS"
            )
            session = app.session()
            self.turn(app, session, "Check the uploader with $review")
            wait_until(
                lambda: self.snapshot(app, session)["name"] == "Review the uploader",
                10,
                "title missing",
            )
            self.assertEqual(
                title_input(provider.title_requests[0]["request"])["message"],
                "Check the uploader with $review",
            )
            self.assertNotIn(
                "PRIVATE_SKILL_INSTRUCTIONS", json.dumps(provider.title_requests)
            )
            self.assertIn("PRIVATE_SKILL_INSTRUCTIONS", json.dumps(provider.requests))

    def test_stop_cancels_only_the_title_within_its_captured_input_boundary(self):
        for stale in [True, False]:
            with self.subTest(stale=stale):
                provider, started, release = self.gated_provider(
                    "Keep the title", lambda _: text("", hang=True)
                )
                with Albedo(provider) as app:
                    session = app.session()
                    before = self.snapshot(app, session)
                    app.prompt(session, "Explain upload retries").close()
                    self.assertTrue(started.wait(10))
                    wait_until(
                        lambda: bool(provider.requests), 10, "main inference missing"
                    )
                    current = self.snapshot(app, session)
                    for snap in [before, current] if stale else [current]:
                        app.api(
                            f"/sessions/{session}/interrupt",
                            {
                                "run_id": snap["status"]["run_id"],
                                "through_input_order": snap["input_order"],
                            },
                            method="POST",
                        ).close()
                        if snap is before:
                            release.set()
                            wait_until(
                                lambda: (
                                    self.snapshot(app, session)["name"]
                                    == "Keep the title"
                                ),
                                10,
                                "stale Stop cancelled newer title",
                            )
                    if not stale:

                        def cancelled():
                            with app.api(f"/sessions/{session}/requests") as resp:
                                return any(
                                    r["kind"] == "title" and r["outcome"] == "failed"
                                    for r in json.load(resp)["items"]
                                )

                        wait_until(cancelled, 10, "Stop left title inference running")
                        release.set()
                        self.assertEqual(
                            self.snapshot(app, session)["name"],
                            "Explain upload retries",
                        )
                    app.idle(session)
                    if not stale:
                        hang_started = threading.Event()

                        def hang_title(request):
                            hang_started.set()
                            return text("", hang=True)

                        provider.title_script = hang_title
                        self.retitle(app, session)
                        self.assertTrue(hang_started.wait(10))
                        self.assertEqual(app.delete_tree(session)["state"], "complete")

    @exclusive
    def test_a_scheduled_prompt_does_not_consume_the_first_human_title(self):
        provider = Provider(lambda _: text("ok"))
        self.addCleanup(provider.close)
        provider.title_script = lambda request: text("Human task")

        def prepare(app):
            app.env["ALBEDO_SCHEDULE_TICK_MS"] = "50"

        with Albedo(provider, prepare=prepare) as app:
            session = app.session()
            app.api(
                "/extensions/schedule/jobs",
                {
                    "session_id": session,
                    "kind": "once",
                    "prompt": "scheduled maintenance",
                    "delay_seconds": 0,
                },
                method="POST",
            ).close()
            wait_until(
                lambda: bool(provider.requests), 10, "scheduled prompt did not run"
            )
            app.idle(session)
            self.assertEqual(provider.title_requests, [])
            self.turn(app, session, "Explain upload retries")
            wait_until(
                lambda: self.snapshot(app, session)["name"] == "Human task",
                10,
                "scheduled work consumed human title",
            )
            self.assertEqual(len(provider.title_requests), 1)
            self.assertEqual(
                title_input(provider.title_requests[0]["request"])["message"],
                "Explain upload retries",
            )

    @exclusive
    def test_interrupted_initial_title_retries_after_daemon_crash(self):
        turn_started = threading.Event()
        turn_release = threading.Event()
        self.addCleanup(turn_release.set)
        first = True

        def main_script(_):
            nonlocal first
            if first:
                first = False
                turn_started.set()
                turn_release.wait(20)
            return text("Main answer")

        provider, started, release = self.gated_provider("Recovered title", main_script)
        with Albedo(provider) as app:
            session = app.session()
            app.prompt(session, "Explain upload retries").close()
            self.assertTrue(started.wait(10), "title generation did not start")
            self.assertTrue(turn_started.wait(10), "main turn did not start")
            provider.title_script = lambda _: text("Recovered title")
            app.restart(crash=True)
            release.set()
            turn_release.set()
            wait_until(
                lambda: self.snapshot(app, session)["name"] == "Recovered title",
                15,
                "interrupted initial title did not retry",
            )

    @exclusive
    def test_fork_and_settled_failed_title_do_not_retrigger_on_reload(self):
        provider = Provider(lambda _: text("ok"))
        self.addCleanup(provider.close)
        provider.title_script = lambda request: error(400, "title failed once")
        with Albedo(
            provider,
            prepare=lambda app: app.env.update(ALBEDO_SCHEDULE_TICK_MS="50"),
        ) as app:
            session = app.session()
            self.turn(app, session, "Explain upload retries")
            wait_until(
                lambda: len(provider.title_requests) == 1,
                10,
                "initial title request did not run",
            )
            wait_until(
                lambda: any(
                    r["kind"] == "title" and r["outcome"] == "failed"
                    for r in json.load(app.api(f"/sessions/{session}/requests"))[
                        "items"
                    ]
                ),
                10,
                "initial title request did not settle",
            )
            checkpoint = [
                item["checkpoint_id"]
                for item in app.history(session)["items"]
                if item["kind"] == "assistant"
            ][-1]
            forked = operation_id()
            app.api(
                f"/sessions/{forked}",
                {
                    "kind": "fork",
                    "source_session_id": session,
                    "checkpoint_id": checkpoint,
                },
                method="PUT",
                headers={"If-None-Match": "*"},
            ).close()
            app.restart(crash=True)
            self.turn(app, session, "second message")
            app.api(
                "/extensions/schedule/jobs",
                {
                    "session_id": forked,
                    "kind": "once",
                    "prompt": "scheduled on fork",
                    "delay_seconds": 0,
                },
                method="POST",
            ).close()
            wait_until(
                lambda: any(
                    "scheduled on fork" in json.dumps(r) for r in provider.requests
                ),
                10,
                "forked session did not run scheduled prompt",
            )
            app.idle(forked)
            self.assertEqual(len(provider.title_requests), 1)
