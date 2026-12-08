//// Claude Code compatible command hooks from `$ALBEDO_HOME/hooks.json`,
//// built on the hook seam: each step of a turn runs the commands configured
//// for its Claude Code event (priv/python/albedo_hook_command.py) and answers
//// their merged verdict. See robot-docs/hooks.md.

import albedo_file
import albedo_sdk/extension
import albedo_sdk/helper
import albedo_sdk/hook
import albedo_sdk/settings
import gleam/bit_array
import gleam/bool
import gleam/dict
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

pub fn extension() -> extension.Extension {
  extension.Extension(
    "hooks",
    "Claude Code compatible command hooks from $ALBEDO_HOME/hooks.json",
    [],
    [
      extension.HookPlugin(
        fn(context, event) {
          fire(settings.home() <> "/hooks.json", context, event)
        },
        fn() {
          let config = settings.home() <> "/hooks.json"
          case
            configured(config, "PreToolUse")
            || configured(config, "PostToolUse")
          {
            True -> None
            False -> Some([])
          }
        },
      ),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn fire(
  config: String,
  context: hook.Context,
  event: hook.Event,
) -> hook.Verdict {
  let #(name, subject, fields) = case event {
    hook.Prompted(text, _) -> #("UserPromptSubmit", "", [
      #("prompt", quote(text)),
    ])
    hook.Calling(call) -> #("PreToolUse", tool(call.name), tool_fields(call))
    hook.Called(call, output, ..) -> #("PostToolUse", tool(call.name), [
      #("tool_response", raw(output)),
      ..tool_fields(call)
    ])
    hook.Stopping(reply, held, ..) -> #("Stop", "", [
      #("stop_hook_active", json.to_string(json.bool(held > 0))),
      #("last_assistant_message", quote(reply)),
    ])
    hook.PreCompact(strategy, trigger, history_items, before_tokens, _) -> #(
      "PreCompact",
      hook.compaction_trigger(trigger),
      [
        #("history_items", int.to_string(history_items)),
        ..compaction_fields(strategy, trigger, before_tokens)
      ],
    )
    hook.PostCompact(
      strategy,
      trigger,
      before_tokens,
      after_tokens,
      folds,
      remaining_items,
      _,
    ) -> #("PostCompact", hook.compaction_trigger(trigger), [
      #("after_tokens", nullable_int(after_tokens)),
      #("folds", nullable_int(folds)),
      #("remaining_items", nullable_int(remaining_items)),
      ..compaction_fields(strategy, trigger, before_tokens)
    ])
  }
  let input =
    object([
      #("session_id", quote(context.session)),
      #("cwd", quote(context.workspace)),
      #("hook_event_name", quote(name)),
      #("transcript_path", quote("")),
      #("permission_mode", quote("default")),
      ..fields
    ])
  let request =
    object([
      #("config", quote(config)),
      #("event", quote(name)),
      #("subject", quote(subject)),
      #("input", input),
    ])
  case event {
    hook.PreCompact(running:, ..) | hook.PostCompact(running:, ..) ->
      evaluate_with(config, name, request, Some(running))
    _ -> evaluate(config, name, request)
  }
}

fn compaction_fields(
  strategy: String,
  trigger: hook.CompactionTrigger,
  before_tokens: option.Option(Int),
) -> List(#(String, String)) {
  [
    #("strategy", quote(strategy)),
    #("trigger", quote(hook.compaction_trigger(trigger))),
    #("before_tokens", nullable_int(before_tokens)),
  ]
}

fn nullable_int(value: option.Option(Int)) -> String {
  json.to_string(json.nullable(value, json.int))
}

/// Runs the commands `config` sets for `event`, answering the helper's
/// verdict, or proceeding without starting it when there are none. An
/// oversized file fails open in Gleam without spawning the helper.
@internal
pub fn evaluate(
  config: String,
  event: String,
  request: String,
) -> hook.Verdict {
  evaluate_with(config, event, request, None)
}

fn evaluate_with(
  config: String,
  event: String,
  request: String,
  progress: option.Option(fn(hook.Running) -> Nil),
) -> hook.Verdict {
  case config_state(config, event) {
    Absent | Unconfigured -> hook.proceed
    Oversized ->
      failed(
        config <> " exceeds " <> int.to_string(max_config_bytes) <> " bytes",
      )
    // The helper enforces each command's own timeout; this only stops
    // waiting on a helper that outlives every one of them.
    Configured -> {
      let run = helper.run("albedo_hook_command.py", "hook", request, _)
      case progress {
        None -> answer(run(660_000))
        Some(running) -> compacting(run, running)
      }
    }
  }
}

/// A compaction phase waits at most 12 s on its helper and fails open even
/// on a verdict too large to read, since nothing in it could stop the fold.
fn compacting(
  run: fn(Int) -> helper.Outcome,
  running: fn(hook.Running) -> Nil,
) -> hook.Verdict {
  running(hook.Started("hooks.json"))
  let outcome = run(12_000)
  running(hook.Finished)
  case outcome {
    helper.Overflowed(_) -> failed("its helper's verdict was too large to read")
    _ -> answer(outcome)
  }
}

/// The verdict a helper run gives. Hooks fail open when they cannot be asked,
/// but a helper that overflowed its output may have been answering with a
/// block among it, so that ends the turn instead: acting on part of an
/// answer could drop a denial.
@internal
pub fn answer(outcome: helper.Outcome) -> hook.Verdict {
  case outcome {
    helper.Exited(0, output) -> {
      let answer = string.trim(output)
      json.parse(answer, verdict())
      |> result.lazy_unwrap(fn() { failed("its helper answered " <> answer) })
    }
    helper.Exited(status, output) ->
      failed("its helper exited " <> int.to_string(status) <> ": " <> output)
    helper.Overflowed(_) -> closed("its helper's verdict was too large to read")
    helper.StartFailed(reason) -> failed(reason)
    helper.TimedOut -> failed("its helper did not answer")
  }
}

/// The names Claude Code's matchers use for albedo's tools inside a cell.
fn tool(name: String) -> String {
  case name {
    "run" -> "Bash"
    "files.edit" -> "Edit"
    "files.write" -> "Write"
    _ -> name
  }
}

fn tool_fields(call: hook.Call) -> List(#(String, String)) {
  [
    #("tool_name", quote(tool(call.name))),
    #("tool_input", raw(call.arguments)),
    #("tool_use_id", quote(call.id)),
  ]
}

fn verdict() -> decode.Decoder(hook.Verdict) {
  let text = decode.optional(decode.string)
  let texts = decode.list(decode.string)
  use block <- decode.optional_field("block", None, text)
  use arguments <- decode.optional_field("arguments", None, text)
  use context <- decode.optional_field("context", [], texts)
  use notes <- decode.optional_field("notes", [], texts)
  use halt <- decode.optional_field("halt", None, text)
  decode.success(hook.Verdict(block, arguments, context, notes, halt))
}

fn failed(reason: String) -> hook.Verdict {
  hook.Verdict(..hook.proceed, notes: ["hooks failed open: " <> reason])
}

fn closed(reason: String) -> hook.Verdict {
  let reason = "hooks failed closed: " <> reason
  hook.Verdict(..hook.proceed, halt: Some(reason), notes: [reason])
}

/// A JSON object from members that are already JSON text, so a tool call's
/// arguments ride along unparsed.
fn object(members: List(#(String, String))) -> String {
  "{"
  <> string.join(
    list.map(members, fn(member) { quote(member.0) <> ":" <> member.1 }),
    ",",
  )
  <> "}"
}

fn quote(text: String) -> String {
  json.to_string(json.string(text))
}

/// `text` itself if it is JSON, else a JSON string of it.
fn raw(text: String) -> String {
  case json.parse(text, decode.dynamic) {
    Ok(_) -> text
    Error(_) -> quote(text)
  }
}

const max_config_bytes = 1_048_576

type ConfigState {
  Absent
  Unconfigured
  Configured
  Oversized
}

/// Whether `config` may set a command for `event`. A missing or unreadable
/// file sets none, and neither does a `hooks` object without a non-empty list
/// for the event. Anything else, including a file that does not parse or
/// exceeds `max_config_bytes`, counts as configured so evaluation reports it.
pub fn configured(config: String, event: String) -> Bool {
  case config_state(config, event) {
    Configured | Oversized -> True
    Absent | Unconfigured -> False
  }
}

fn config_state(config: String, event: String) -> ConfigState {
  case albedo_file.read_prefix(config, max_config_bytes + 1) {
    Error(_) -> Absent
    Ok(bytes) -> parse_config_state(bytes, event)
  }
}

fn parse_config_state(bytes: BitArray, event: String) -> ConfigState {
  use <- bool.guard(
    when: bit_array.byte_size(bytes) > max_config_bytes,
    return: Oversized,
  )
  let hooks = decode.at(["hooks"], decode.dict(decode.string, decode.dynamic))
  case json.parse_bits(bytes, hooks) {
    Error(_) -> Configured
    Ok(hooks) ->
      case
        dict.get(hooks, event)
        |> result.try(fn(commands) {
          decode.run(commands, decode.list(decode.dynamic))
          |> result.replace_error(Nil)
        })
      {
        Ok([_, ..]) -> Configured
        _ -> Unconfigured
      }
  }
}
