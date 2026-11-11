"""A session's name: the model may choose one, the person's own always wins.

The model's name is the session's title, kept apart from the person's so that
a refusal, an etag and the generated title all behave as the docs say; only a
daemon, its storage and a kernel's `commands` object show all of that at once.
"""

import json
import threading
import unittest

from harness import (
    Albedo,
    cell_output,
    latest_user,
    Provider,
    exclusive,
    python,
    text,
    wait_until,
)
from fake_provider import error, title_input


def tool_output(request):
    """What the cell the model just ran printed."""
    last = request["messages"][-1]
    if last.get("role") != "tool":
        return None
    return cell_output(last["content"])


class SessionNameTests(unittest.TestCase):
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

    def shown(self, app, session):
        with app.api(f"/sessions/{session}?tail=0") as response:
            snapshot = json.load(response)
        return snapshot["name"], snapshot["automatic_name"]

    def turn(self, app, session, prompt):
        app.prompt(session, prompt).close()
        app.idle(session)

    def configuration(self, app, session):
        with app.api(f"/sessions/{session}?view=configuration") as response:
            json.load(response)
            return response.headers["ETag"]

    def set_name(self, app, session, name, etag):
        app.api(
            f"/sessions/{session}?view=configuration",
            {"name": name},
            method="PATCH",
            headers={"If-Match": etag},
        ).close()

    def test_the_model_names_a_session_and_the_person_outranks_it(self):
        with Albedo(self.provider) as app:
            session = app.session()
            etag = self.configuration(app, session)

            self.turn(app, session, "tell me about apples")
            self.assertEqual(self.shown(app, session)[0], "tell me about apples")
            self.assertIn("commands.rename", json.dumps(self.provider.requests[0]))

            # The model names it; the same name again changes nothing.
            self.turn(app, session, "name it please")
            named, again = self.outputs[-1].split("\n")[:2]
            self.assertIn("'source': 'model'", named)
            self.assertIn("apple pie recipe", again)
            self.assertEqual(self.shown(app, session), ("apple pie recipe",) * 2)

            # Later messages do not take the name back.
            self.turn(app, session, "now bananas")
            self.assertEqual(self.shown(app, session)[0], "apple pie recipe")

            # It is no configuration edit: the person's validator still holds.
            self.assertEqual(self.configuration(app, session), etag)
            self.turn(app, session, "who named this")
            self.assertIn("'source': 'model'", self.outputs[-1])

            # The person's name wins, and the model is told to leave it.
            self.set_name(app, session, "My name", etag)
            self.assertEqual(self.shown(app, session)[0], "My name")
            self.turn(app, session, "rename again")
            self.assertIn("REFUSED", self.outputs[-1])
            self.assertIn("My name", self.outputs[-1])
            self.assertEqual(self.shown(app, session)[0], "My name")
            self.turn(app, session, "who named this")
            self.assertIn("'source': 'user'", self.outputs[-1])

            # Clearing theirs shows the model's again.
            self.set_name(app, session, None, self.configuration(app, session))
            self.assertEqual(self.shown(app, session)[0], "apple pie recipe")

    def test_clients_are_offered_rename_as_a_read_and_a_change_of_the_name(self):
        with Albedo(self.provider) as app:
            session = app.session()
            self.turn(app, session, "hello")
            with app.api(f"/sessions/{session}/catalog") as response:
                commands = json.load(response)["loaded"]["commands"]
            offered = {
                entry["delivery"]: entry
                for entry in commands
                if entry["slash_name"] == "/rename"
            }
            self.assertEqual(sorted(offered), ["mutation", "read"])
            change = offered["mutation"]["operation"]
            self.assertEqual(change["method"], "PATCH")
            self.assertEqual(
                change["body"], {"/name": {"source": "form", "pointer": "/name"}}
            )
            self.assertEqual(
                [argument["name"] for argument in offered["mutation"]["arguments"]],
                ["name"],
            )

    def test_an_agent_is_named_by_whoever_started_it_not_by_the_user(self):
        # Creating one fills `name` too, so only who started it tells them apart.
        with Albedo(self.provider) as app:
            session = app.session()
            self.turn(app, session, "start the agents")
            wait_until(
                lambda: sum("REFUSED" in output for output in self.outputs) >= 2,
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


class GeneratedTitleTests(unittest.TestCase):
    def snapshot(self, app, session):
        with app.api(f"/sessions/{session}?tail=0") as response:
            return json.load(response)

    def test_title_runs_alongside_the_answer_and_updates_after_it(self):
        started = threading.Event()
        release = threading.Event()
        provider = Provider(lambda _: text("Main answer"))
        self.addCleanup(provider.close)
        self.addCleanup(release.set)

        def title_reply(request):
            started.set()
            if not release.wait(15):
                raise AssertionError("title response was not released")
            return text("Fix upload retries")

        provider.title_script = title_reply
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
            app.prompt(session, "Also handle timeouts").close()
            app.idle(session)
            self.assertEqual(len(provider.title_requests), 1)

    def test_newer_manual_and_model_names_win_over_pending_titles(self):
        for manual in [True, False]:
            with self.subTest(manual=manual):
                started = threading.Event()
                release = threading.Event()
                provider = Provider(
                    lambda request: (
                        text("ok")
                        if manual or tool_output(request) is not None
                        else python("await commands.rename('Model name')")
                    )
                )
                self.addCleanup(provider.close)
                self.addCleanup(release.set)

                def title_reply(request):
                    started.set()
                    release.wait(15)
                    return text("Stale name")

                provider.title_script = title_reply
                with Albedo(provider) as app:
                    session = app.session()
                    app.prompt(session, "Help with upload retries").close()
                    self.assertTrue(started.wait(10))
                    if manual:
                        with app.api(
                            f"/sessions/{session}?view=configuration"
                        ) as response:
                            json.load(response)
                            etag = response.headers["ETag"]
                        app.api(
                            f"/sessions/{session}?view=configuration",
                            {"name": "My name"},
                            method="PATCH",
                            headers={"If-Match": etag},
                        ).close()
                    app.idle(session)
                    release.set()
                    wait_until(
                        lambda: len(provider.title_requests) == 1,
                        5,
                        "title request missing",
                    )
                    self.assertEqual(
                        self.snapshot(app, session)["name"],
                        "My name" if manual else "Model name",
                    )

    def test_retitle_uses_conversation_and_preserves_the_name_on_failure(self):
        provider = Provider(lambda _: text("Use exponential backoff for the uploader."))
        self.addCleanup(provider.close)
        with Albedo(provider) as app:
            session = app.session()
            app.prompt(session, "Fix upload retries").close()
            app.idle(session)
            # The default title responder fails. Another message does not retry it.
            app.prompt(session, "Include jitter").close()
            app.idle(session)
            wait_until(
                lambda: len(provider.title_requests) == 1,
                5,
                "automatic title request missing",
            )
            provider.title_script = lambda request: text("Uploader backoff")
            app.api(f"/sessions/{session}/title-generation", {}, method="POST").close()
            wait_until(
                lambda: self.snapshot(app, session)["name"] == "Uploader backoff",
                10,
                "regenerated title missing",
            )
            request = json.dumps(provider.title_requests[-1])
            self.assertIn("Include jitter", request)
            self.assertIn("exponential backoff", request)
            provider.title_script = lambda request: error(400, "title unavailable")
            app.api(f"/sessions/{session}/title-generation", {}, method="POST").close()
            self.assertEqual(self.snapshot(app, session)["name"], "Uploader backoff")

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
            app.prompt(session, "Check the uploader with $review").close()
            app.idle(session)
            wait_until(
                lambda: self.snapshot(app, session)["name"] == "Review the uploader",
                10,
                "title missing",
            )
            title = title_input(provider.title_requests[0]["request"])
            self.assertEqual(title["message"], "Check the uploader with $review")
            self.assertNotIn(
                "PRIVATE_SKILL_INSTRUCTIONS", json.dumps(provider.title_requests)
            )
            self.assertIn("PRIVATE_SKILL_INSTRUCTIONS", json.dumps(provider.requests))

    def test_stop_cancels_only_the_title_within_its_captured_input_boundary(self):
        for stale in [True, False]:
            with self.subTest(stale=stale):
                started = threading.Event()
                release = threading.Event()
                self.addCleanup(release.set)
                provider = Provider(lambda request: text("", hang=True))
                self.addCleanup(provider.close)

                def title_reply(request):
                    started.set()
                    release.wait(15)
                    return text("Keep the title")

                provider.title_script = title_reply
                with Albedo(provider) as app:
                    session = app.session()
                    before = self.snapshot(app, session)
                    app.prompt(session, "Explain upload retries").close()
                    self.assertTrue(started.wait(10))
                    wait_until(
                        lambda: bool(provider.requests), 10, "main inference missing"
                    )
                    current = self.snapshot(app, session)
                    captured = before if stale else current
                    app.api(
                        f"/sessions/{session}/interrupt",
                        {
                            "run_id": captured["status"]["run_id"],
                            "through_input_order": captured["input_order"],
                        },
                        method="POST",
                    ).close()
                    if stale:
                        release.set()
                        wait_until(
                            lambda: (
                                self.snapshot(app, session)["name"] == "Keep the title"
                            ),
                            10,
                            "stale Stop cancelled newer title work",
                        )
                        app.api(
                            f"/sessions/{session}/interrupt",
                            {
                                "run_id": current["status"]["run_id"],
                                "through_input_order": current["input_order"],
                            },
                            method="POST",
                        ).close()
                    else:

                        def cancelled_title():
                            with app.api(
                                f"/sessions/{session}/context?view=requests"
                            ) as response:
                                return any(
                                    row["kind"] == "title"
                                    and row["outcome"] == "failed"
                                    for row in json.load(response)["items"]
                                )

                        wait_until(
                            cancelled_title, 10, "Stop left title inference running"
                        )
                        release.set()
                        self.assertEqual(
                            self.snapshot(app, session)["name"],
                            "Explain upload retries",
                        )
                    app.idle(session)

    @exclusive
    def test_a_scheduled_prompt_does_not_consume_the_first_human_title(self):
        provider = Provider(lambda request: text("ok"))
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
            app.prompt(session, "Explain upload retries").close()
            app.idle(session)
            wait_until(
                lambda: self.snapshot(app, session)["name"] == "Human task",
                10,
                "scheduled work consumed the human title attempt",
            )
            self.assertEqual(len(provider.title_requests), 1)
            self.assertEqual(
                title_input(provider.title_requests[0]["request"])["message"],
                "Explain upload retries",
            )
