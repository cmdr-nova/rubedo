# Hooks (`albedo_ext_hooks`)

`"hooks"` ([`extension.gleam`](src/albedo_ext_hooks/extension.gleam), off by
default) runs Claude Code compatible command hooks configured in
`$ALBEDO_HOME/hooks.json`.

The file is limited to 1 MiB. A larger file fails open with a note naming it,
without starting the helper. The helper bounds its own read too, so a file that
grows past the limit after the extension's check also fails open. The helper
decodes the file strictly as UTF-8 before parsing it, because Python's
`json.loads` would otherwise accept UTF-16 or UTF-32 bytes and strip a
byte-order mark. A file in another encoding, or with a byte-order mark, fails
open.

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

The merged verdict is kept within 8 MiB. When it would be larger, the helper
keeps the decision fields (`block`, `halt`, `arguments`) whole. It then keeps
context, then notes, in order while they fit, and adds a note counting what it
dropped. When the decision fields alone do not fit, the verdict halts the turn.
The extension reads at most 16 MiB of the helper's output. Past that it sees
`Overflowed` rather than part of an answer and ends the turn, because the part
it dropped may have held a block. This is the one failure that fails closed. A
helper that overflowed stays `Overflowed` when it then outlives the wait or its
cancellation cleanup fails.

Commands run in separate process groups cleaned up on completion or timeout. The
extension stops waiting for the helper after 660 s, using the SDK helper owner's
5 s cancellation handshake and returning `StartFailed` on cleanup failure,
unless the helper had already overflowed.

## Compaction hooks

Use `PreCompact` and `PostCompact` in the same `hooks.json`. A matcher tests the
trigger: `manual` for `/compact`, `auto` for the strategy's threshold, or
`overflow` when a provider refuses a request that is too large. Omit the matcher
to run for all three.

- `PreCompact` runs before the strategy folds. Its JSON includes `strategy`,
  `trigger`, `history_items` (the number of history inputs, not the number to
  evict), and `before_tokens`. A command can return
  `{"hookSpecificOutput":{"additionalContext":"Saved a helper at bin/check"}}`.
  Albedo passes up to 4,000 characters of combined context to every summary,
  merge, and notes rewrite in that fold, after its own instructions. It does
  not add that text to the transcript. A fold that does not use a summarizer,
  such as a visual archive without a notes layer, ignores it.
- `PostCompact` runs after a new fold is committed, before the next main request
  is built. Its JSON includes `strategy`, `trigger`, `before_tokens`,
  `after_tokens`, `folds` (leading stored-fold inputs), and `remaining_items`
  (all inputs in the new projection, including folds). A token count is null
  when the strategy did not measure or estimate it. If a committed fold could
  not be projected, all three fields about the new projection are null. No post
  hook runs for a no-op or a failed fold.

Both events include the usual `session_id`, `cwd`, and `hook_event_name`, not
raw transcript text. Both fail open, even on a denial or output overflow. The
command timeout is capped at 10 s and the whole helper has 12 s per phase, plus
its existing cleanup wait. `systemMessage` and failure notes use the hook note
channel. Compaction progress shows the phase running and the hook running in it;
hooks.json's commands run as one hook, named `hooks.json`.

See [the core hooks contract](../../robot-docs/hooks.md).
