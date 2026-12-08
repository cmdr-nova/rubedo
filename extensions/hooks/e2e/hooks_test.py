"""Command hooks from hooks.json through the assembled daemon.

The defect class: the hooks extension's helper process never asked, the
event it is given mapped wrongly (tool names, payload fields), or a verdict
lost on the way back across the kernel for calls made inside a cell. The
helper is a Python process the daemon starts per hook event and the gated
calls run in the real kernel, so only the assembled system shows them. The
loop's handling of verdicts is tested in
apps/albedo/test/albedo/model_loop/hook_verdicts_test.gleam, the command
runner in test/harness/hook_command_test.py, and verdict merging in
packages/albedo_sdk/test/albedo_sdk/hook_test.gleam. Compaction hooks are
here for the same reason: the helper is asked mid-fold, and its context
must reach the summarizer's request and never the transcript. The test owns
the global hooks.json."""

import json
from typing import Any

from harness import (
    Albedo,
    Provider,
    Reply,
    conversation,
    python,
    text,
)


def configure(app: Albedo, *definitions: tuple[str, str, str, int]) -> None:
    hooks = {}
    for n, (event, matcher, body, timeout) in enumerate(definitions):
        script = app.workspace / f"hook-{n}.sh"
        script.write_text(body)
        command = {"type": "command", "command": f"sh {script}", "timeout": timeout}
        hooks.setdefault(event, []).append({"matcher": matcher, "hooks": [command]})
    (app.home / "hooks.json").write_text(json.dumps({"hooks": hooks}))


def enable(app: Albedo) -> None:
    with app.api("/settings/extensions") as response:
        validator = response.getheader("ETag")
        response.read()
    app.api(
        "/settings/extensions",
        {"defaults": {"hooks": True}},
        method="PATCH",
        headers={"If-Match": validator},
    ).close()


def turn(
    app: Albedo, provider: Provider, sid: str, prompt: str
) -> list[dict[str, Any]]:
    before = len(provider.requests)
    app.prompt(sid, prompt).close()
    app.idle(sid)
    return [r["request"] for r in provider.requests[before:]]


def test_inner_calls_are_gated_and_rewritten() -> None:
    replies: list[Reply] = []
    with (
        Provider(lambda _: replies.pop(0) if replies else text("done")) as provider,
        Albedo(provider, protocol="responses") as app,
    ):
        enable(app)
        sid = app.session()
        configure(
            app,
            ("UserPromptSubmit", "", "cat > prompt-input", 5),
            ("PreToolUse", "^Bash$", "grep -q forbidden && exit 2; exit 0", 5),
            (
                "PreToolUse",
                "^Write$",
                (
                    """echo '{"hookSpecificOutput":{"updatedInput":"""
                    """{"file_path":"rewritten","content":"safe"}}}'"""
                ),
                5,
            ),
            (
                "PostToolUse",
                "^Bash$",
                """echo '{"hookSpecificOutput":{"additionalContext":"POST_BASH"}}'""",
                5,
            ),
        )
        replies[:] = [
            python(
                "try:\n    run('touch', 'forbidden')\n"
                "except PermissionError as e:\n    print('REFUSED', e)\n"
                "files.write('original', 'oops')\n"
                "job = run('true'); await job; print(job.tail())"
            ),
            text("done"),
        ]
        requests = turn(app, provider, sid, "actual prompt")
        payload = json.loads((app.workspace / "prompt-input").read_text())
        assert payload["hook_event_name"] == "UserPromptSubmit"
        assert payload["prompt"] == "actual prompt"
        assert payload["session_id"] == sid
        assert payload["cwd"] == str(app.workspace)
        assert not (app.workspace / "forbidden").exists()
        assert not (app.workspace / "original").exists()
        assert (app.workspace / "rewritten").read_text() == "safe"
        result = json.dumps(conversation(requests[-1]))
        assert "REFUSED" in result
        assert "POST_BASH" in result


def test_compaction_hooks_steer_the_fold_and_hear_its_outcome() -> None:
    with (
        Provider(lambda _: text("done")) as provider,
        Albedo(provider, protocol="responses") as app,
    ):
        enable(app)
        sid = app.session()
        context = """'{"hookSpecificOutput":{"additionalContext":"FOLD_THIS_FACT"}}'"""
        configure(
            app,
            ("PreCompact", "^manual$", f"cat > pre-compact; echo {context}", 5),
            ("PostCompact", "^manual$", "cat > post-compact", 5),
        )
        for index in range(4):
            turn(app, provider, sid, f"history {index}")
        before = len(provider.requests)
        result = app.compact(sid, {"strategy": "rolling"})
        assert result["state"] == "compacted", result
        app.idle(sid)
        assert "FOLD_THIS_FACT" in json.dumps(provider.requests[before:])
        assert "FOLD_THIS_FACT" not in json.dumps(app.history(sid))
        payload = json.loads((app.workspace / "pre-compact").read_text())
        assert payload["hook_event_name"] == "PreCompact"
        assert payload["session_id"] == sid
        assert payload["strategy"] == "rolling"
        assert payload["trigger"] == "manual"
        assert payload["history_items"] >= 8
        outcome = json.loads((app.workspace / "post-compact").read_text())
        assert outcome["hook_event_name"] == "PostCompact"
        assert outcome["folds"] > 0
        assert outcome["remaining_items"] < payload["history_items"]
