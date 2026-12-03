# Hooks (`albedo_ext_hooks`)

`"hooks"` ([`extension.gleam`](src/albedo_ext_hooks/extension.gleam), off by
default) runs Claude Code compatible command hooks configured in
`$ALBEDO_HOME/hooks.json`.

- **Requires**: `[]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `HookPlugin`

The extension maps SDK turn events (`Prompted`, `Calling`, `Called`, `Stopping`)
to `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, and `Stop`. It keeps raw
model-facing prompt text on `UserPromptSubmit` and maps inner `run`,
`files.edit`, and `files.write` calls to `Bash`, `Edit`, and `Write`.

[`albedo_hook_command.py`](../../python/albedo_hook_command.py) runs matching
hooks with JSON on stdin in the session workspace (or the helper directory if
the workspace is missing). The default per-command timeout is 600 s. Exit status
2 blocks, while other failures and invalid output fail open with a note, so
command hooks are not a fail-closed security boundary.

Commands run in separate process groups cleaned up on completion or timeout. The
extension stops waiting for the helper after 660 s, using the SDK helper owner's
5 s cancellation handshake and returning `StartFailed` on cleanup failure.

See [the core hooks contract](../../robot-docs/hooks.md).
