"""Concurrent child kernel boot stays responsive and forwards all answers."""

import json
import os
import time
import unittest
import urllib.error
from typing import Any

from harness import (
    Albedo,
    Provider,
    Reply,
    latest_user,
    operation_id,
    python,
    text,
)

HEAVY = os.environ.get("ALBEDO_E2E_HEAVY") == "1"
ROOTS = 4 if HEAVY else 2
CHILDREN = 12 if HEAVY else 4


class AgentsSwarmTests(unittest.TestCase):
    def test_children_boot_without_blocking_actors_or_losing_answers(self) -> None:
        def script(request: dict[str, Any]) -> Reply:
            last = request["messages"][-1]
            if last.get("role") == "user" and 'kind="task"' in latest_user(request):
                return python("await mail.submit('parent', 'done')\nprint('cell ran')")
            return text("done")

        provider = Provider(script)
        try:
            with Albedo(provider) as app:
                roots = [app.session() for _ in range(ROOTS)]
                children = []
                children_by_root = {root: [] for root in roots}
                started = time.monotonic()
                for root in roots:
                    for number in range(CHILDREN):
                        child = operation_id()
                        with app.api(
                            f"/sessions/{child}",
                            {
                                "kind": "child",
                                "parent_id": root,
                                "address": f"sp-{number}",
                                "name": f"sp-{number}",
                                "initial_input_id": operation_id(),
                                "task": f"count to {number}",
                            },
                            method="PUT",
                            headers={"If-None-Match": "*"},
                        ) as response:
                            self.assertEqual(json.load(response)["id"], child)
                        children.append(child)
                        children_by_root[root].append(child)
                self.assertLess(
                    time.monotonic() - started, 30, "spawn must not await kernel boot"
                )
                slowest = 0.0
                deadline = time.monotonic() + 300
                while time.monotonic() < deadline:
                    answers = self.answers(app, roots)
                    tick = time.monotonic()
                    for root in roots:
                        with app.api(
                            f"/sessions?scope=all&family_id={root}"
                        ) as response:
                            self.assertEqual(
                                len(json.load(response)["items"]), CHILDREN + 1
                            )
                    for child in children[::6]:
                        with app.api(f"/sessions/{child}?tail=0") as response:
                            json.load(response)
                    slowest = max(slowest, time.monotonic() - tick)
                    if all(
                        set(senders) == set(children_by_root[root])
                        for root, senders in zip(roots, answers, strict=True)
                    ):
                        break
                    time.sleep(0.5)
                for session in children + roots:
                    app.idle(session)
                for root, senders in zip(roots, self.answers(app, roots), strict=True):
                    with self.subTest(root=root):
                        self.assertCountEqual(senders, children_by_root[root])
                self.assertLess(
                    slowest, 5, "status and tree calls must stay responsive"
                )
                # Fast kernels can finish before the first status poll. Their
                # completed Python outputs prove every child actually booted.
                completed = [
                    record
                    for record in provider.requests
                    if record["request"]["messages"][-1].get("role") == "tool"
                    and "cell ran"
                    in record["request"]["messages"][-1].get("content", "")
                ]
                self.assertEqual(len(completed), ROOTS * CHILDREN)
                with app.api("/server") as response:
                    self.assertEqual(json.load(response)["state"], "ready")
        finally:
            provider.close()

    def test_explicit_session_provider_binds_and_unknown_profile_is_rejected(
        self,
    ) -> None:
        provider = Provider(lambda _request: text("ok"))
        try:
            with Albedo(provider) as app:
                session = app.session()
                with app.api("/sessions") as response:
                    info = next(
                        item
                        for item in json.load(response)["items"]
                        if item["id"] == session
                    )
                self.assertEqual(info["provider_profile"], app.profile)
                with self.assertRaises(urllib.error.HTTPError) as rejected:
                    app.api(
                        f"/sessions/{operation_id()}",
                        {
                            "kind": "new",
                            "workspace": str(app.workspace),
                            "provider_profile": "not-configured",
                        },
                        method="PUT",
                        headers={"If-None-Match": "*"},
                    ).close()
                self.assertEqual(rejected.exception.code, 400)
        finally:
            provider.close()

    @staticmethod
    def answers(app: Albedo, roots: list[str]) -> list[list[str]]:
        answers = []
        for root in roots:
            with app.api(f"/sessions/{root}/history?limit=200") as response:
                items = json.load(response)["items"]
            answers.append(
                [
                    item["mail"]["sender_session_id"]
                    for item in items
                    if item["kind"] == "user"
                    and (item.get("mail") or {}).get("kind") == "message"
                    and item["content"][0]["text"] == "done"
                ]
            )
        return answers
