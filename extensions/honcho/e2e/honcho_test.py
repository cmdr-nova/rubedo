"""Honcho memory through the assembled daemon: a turn's transcript reaches a
real Honcho HTTP server through the configured network route after a restart
on the same home, and the kernel's `honcho` binding reads it back in another
session. Ledger, gating, fork, and Discord rules are tested beside the
extension in extensions/honcho/test."""

import contextlib
import json
from urllib.parse import urlsplit

from harness import (
    Albedo,
    Provider,
    Reply,
    conversation,
    python,
    text,
    wait_until,
)
from scenario_support._honcho_support import Honcho
from scenario_support.network_support import TunnelProxy


def configure(app: Albedo, proxy: TunnelProxy, *, enabled: bool = True) -> None:
    app.write_extensions(
        {
            "enabled": {"honcho": enabled, "discord": False},
            "network": {
                "proxies": {"test": proxy.url},
                "services": {"honcho": "test"},
            },
            "honcho": {
                "endpoint": "http://honcho.invalid",
                "workspace": "fixture",
                "humanPeer": "person",
                "assistantPeer": "albedo",
            },
        }
    )
    app.store_secrets("honcho", {"apiKey": "fixture-key"})


def select(app: Albedo, session: str, *, enabled: bool | None) -> None:
    app.patch_session(session, {"selection": {"extensions": {"honcho": enabled}}})
    app.api(f"/sessions/{session}/reload", {"target": "session"}).close()


def test_committed_conversation_survives_restart_and_informs_another_session() -> None:
    replies: list[Reply] = []
    with (
        contextlib.closing(Honcho()) as honcho,
        contextlib.closing(
            TunnelProxy(
                targets={"honcho.invalid": ("127.0.0.1", urlsplit(honcho.url).port)}
            )
        ) as proxy,
        Provider(
            lambda _: replies.pop(0) if replies else text("Understood.")
        ) as provider,
    ):
        honcho.offline.set()
        honcho.lose_next_receipt = True

        def enable_default(app: Albedo) -> None:
            configure(app, proxy)
            honcho.offline.clear()

        with Albedo(
            provider,
            prepare=lambda app: configure(app, proxy, enabled=False),
            protocol="responses",
        ) as app:
            first = app.session()
            app.prompt(first, "Before enrollment.").close()
            app.idle(first)
            select(app, first, enabled=True)
            app.prompt(first, "I prefer narrow diffs.").close()
            app.idle(first)
            assert honcho.attempted.wait(30), "no Honcho write attempted"
            app.patch_session(first, {"name": "Memory example"})
            app.restart(prepare=enable_default)
            wait_until(
                lambda: len(honcho.messages) >= 2, 30, "no catch-up after restart"
            )
            assert [(m["peer_id"], m["content"]) for m in honcho.messages] == [
                ("person", "I prefer narrow diffs."),
                ("albedo", "Understood."),
            ]
            second = app.session()
            select(app, second, enabled=False)
            private_request = len(provider.requests)
            app.prompt(second, "A private turn.").close()
            app.idle(second)
            request = provider.requests[private_request]["request"]
            assert "Prefers narrow diffs." not in json.dumps(conversation(request))
            select(app, second, enabled=None)
            before = len(provider.requests)
            # Peer chat can spend longer generating its answer than connecting.
            honcho.chat_delay = 4
            replies.append(python('print(await honcho.ask("What do I prefer?"))'))
            app.prompt(second, "What kind of diffs do I prefer?").close()
            app.idle(second)
            request = provider.requests[before]["request"]
            assert "Prefers narrow diffs." in json.dumps(conversation(request))
            tool_results = [
                entry
                for entry in app.history(second)["items"]
                if entry["kind"] == "tool"
            ]
            assert "Prefers narrow diffs." in json.dumps(tool_results)
            honcho.chat_delay = 0
            wait_until(
                lambda: len(honcho.messages) >= 4,
                30,
                "second session did not sync",
            )
            assert [m["content"] for m in honcho.messages[2:]] == [
                "What kind of diffs do I prefer?",
                "Understood.",
            ]
            replies.append(python("print(await honcho.status())"))
            app.prompt(second, "Status check.").close()
            app.idle(second)
            tool_results = [
                entry
                for entry in app.history(second)["items"]
                if entry["kind"] == "tool"
            ]
            assert "'workspace': 'fixture'" in json.dumps(tool_results)
            assert "'enrolled': True" in json.dumps(tool_results)
            assert "'paused': None" in json.dumps(tool_results)

            question = "What did the user ask me to test in this session?"
            for session in (first, second):
                with app.api(f"/extensions/honcho/sessions/{session}") as response:
                    remote = json.load(response)["status"]["remote_session"]
                replies.append(python(f"print(await honcho.ask({question!r}))"))
                app.prompt(session, question).close()
                app.idle(session)
                assert honcho.chats[-1] == ("person", question, remote)
