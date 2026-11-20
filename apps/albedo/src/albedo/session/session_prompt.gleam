//// Cache accounting when a session prompt changes.

import albedo_sdk/session_info

import albedo/history/conversation
import albedo/model_loop/loop
import albedo/observation/events as view
import albedo/runtime
import albedo/session/session_history
import albedo/session/session_state
import albedo/storage/requests
import albedo_model as types
import albedo_sdk/context_block.{type ContextBlock}
import albedo_sdk/history
import albedo_sdk/storage
import albedo_sdk/transcript
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// A changed prompt invalidates the provider's cached prefix, so the next
/// request uses the current prompt: any pin is released and cached-usage
/// metadata, which described the old prefix, is cleared.
pub fn reset_prompt_cache(
  state: session_state.State(message),
  namespace: String,
) -> session_state.State(message) {
  let ledger = runtime.ledger(state.host)
  let released = case state.pin {
    loop.Pinned(..) -> conversation.clear_prompt_pin(ledger, state.info.id)
    loop.Unpinned -> Ok(Nil)
  }
  // A failed release keeps the pin; the metadata it described is stale either way.
  let pin = case released {
    Ok(_) -> loop.Unpinned
    Error(_) -> state.pin
  }
  let state =
    session_state.State(
      ..state,
      pin: pin,
      prepared_head: None,
      latest_usage: None,
    )
  let state =
    session_state.emit(
      state,
      view.note(
        "daemon",
        "extensions reloaded; prompt cache usage reset; " <> namespace,
      ),
    )
  case released, conversation.clear_usage(ledger, state.info.id) {
    Ok(_), Ok(_) -> state
    Error(error), _ | _, Error(error) ->
      session_state.emit(
        state,
        view.error(
          "extensions reloaded but the previous prompt cache state could not be cleared: "
          <> error,
        ),
      )
  }
}

/// A changed tool set uses the current prompt instead of pinning an
/// incompatible prefix. Record the actual adoption in durable history too.
pub fn record_capability_change(
  state: session_state.State(message),
  reason: String,
) -> Result(session_state.State(message), String) {
  let update =
    transcript.note_row(
      "capabilities changed",
      "Session capabilities changed. "
        <> reason
        <> ". The session's tool capabilities were reloaded.\n"
        <> "Call commands.catalog() for the current command and skill catalog.",
    )
  use timestamp <- result.try(conversation.commit_notes(
    runtime.ledger(state.host),
    state.info.id,
    [update],
    session_info.Idle,
  ))
  Ok(session_history.remember(state, [update.0], timestamp))
}

fn context_changes(
  previous: List(ContextBlock),
  current: List(ContextBlock),
) -> String {
  let #(before_append, before) =
    list.partition(previous, fn(block) {
      block.name == context_block.append_system
    })
  let #(after_append, after) =
    list.partition(current, fn(block) {
      block.name == context_block.append_system
    })
  let replaced =
    after
    |> list.filter(fn(block) { !list.contains(before, block) })
    |> list.map(fn(block) {
      "Current context for "
      <> block.name
      <> " (supersedes any earlier version):\n"
      <> context_block.render(block)
    })
  let names = list.map(after, fn(block) { block.name })
  let removed =
    before
    |> list.filter(fn(block) { !list.contains(names, block.name) })
    |> list.map(fn(block) {
      "Context removed: "
      <> block.name
      <> ". Its earlier instructions and catalog no longer apply."
    })
  let append_change = case before_append == after_append {
    True -> []
    False ->
      case after_append {
        [] -> ["APPEND_SYSTEM.md no longer applies."]
        _ -> [
          "Current APPEND_SYSTEM.md (supersedes earlier contents):\n"
          <> string.join(list.map(after_append, context_block.render), "\n\n"),
        ]
      }
  }
  list.append(list.append(replaced, removed), append_change)
  |> string.join("\n\n")
}

fn changes(previous: String, current: String) -> String {
  case previous == current {
    True -> ""
    False ->
      "Current system instructions (supersede earlier system instructions):\n"
      <> current
      <> "\n\n"
  }
}

/// Saves the prompt the model now knows the session by, so a composition
/// prepared afresh can be compared against it.
pub fn remember_prompt(
  state: session_state.State(message),
) -> session_state.State(message) {
  case session_state.composition(state) {
    Some(kernel) -> remember_prompt_with(state, runtime.tools(kernel))
    None -> state
  }
}

/// `remember_prompt` for a composition that offers `tools`. A reload that
/// leaves no kernel running still knows the tools it applied; without this
/// the kernel that later arrives finds the old prompt saved and announces
/// the change a second time.
pub fn remember_prompt_with(
  state: session_state.State(message),
  tools: List(types.Tool),
) -> session_state.State(message) {
  case runtime.peek_prompt(state.host, state.info.id) {
    Some(#(instructions, context)) -> {
      let #(ledger, session) = #(runtime.ledger(state.host), state.info.id)
      let prompt = conversation.PinnedPrompt(instructions, context)
      let tools = requests.tools_hash(tools)
      session_state.write_then(
        state,
        fn() { conversation.remember_prompt(ledger, session, prompt, tools) },
        fn(state, saved) {
          case saved {
            Ok(_) -> state
            Error(error) ->
              session_state.emit(
                state,
                view.error("the session prompt could not be saved: " <> error),
              )
          }
        },
      )
    }
    None -> state
  }
}

/// A kernel arrived, maybe with a composition prepared afresh after a daemon
/// restart or an unload, which read its context again. The model still knows
/// the prompt it was last told: an unchanged one needs nothing, a changed one
/// with the same tools is pinned and announced as a live reload would be, and
/// a changed tool set misses the cache anyway, so the current prompt is used.
pub fn reconcile_prompt(
  state: session_state.State(message),
) -> session_state.State(message) {
  let current =
    runtime.peek_prompt(state.host, state.info.id)
    |> option.map(fn(prompt) { conversation.PinnedPrompt(prompt.0, prompt.1) })
  let tools =
    option.map(session_state.composition(state), fn(kernel) {
      requests.tools_hash(runtime.tools(kernel))
    })
  case conversation.known_prompt(runtime.ledger(state.host), state.info.id) {
    Error(error) ->
      session_state.emit(
        state,
        view.error("the saved session prompt could not be read: " <> error),
      )
    Ok(Some(#(known, known_tools))) if Some(known_tools) == tools ->
      case Some(known) == current {
        True -> state
        False -> pin_known_prompt(state, known)
      }
    Ok(_) -> remember_prompt(state)
  }
}

fn pin_known_prompt(
  state: session_state.State(message),
  known: conversation.PinnedPrompt,
) -> session_state.State(message) {
  case pin_changed_prompt(state, Some(#(known.instructions, known.context))) {
    // Without history there is no cached prompt to keep.
    Ok(#(state, "")) -> state
    Ok(#(state, detail)) ->
      session_state.emit(
        state,
        view.note(
          "daemon",
          "the session prompt changed while unloaded" <> detail,
        ),
      )
    Error(error) ->
      session_state.emit(
        state,
        view.error(
          "the session prompt changed while unloaded, but the capability notice could not be saved: "
          <> error,
        ),
      )
  }
  |> remember_prompt
}

/// Pin the old prompt until compaction, while reporting live capability changes.
pub fn pin_changed_prompt(
  state: session_state.State(message),
  previous: Option(#(String, List(ContextBlock))),
) -> Result(#(session_state.State(message), String), String) {
  let current = runtime.peek_prompt(state.host, state.info.id)
  case previous, current {
    Some(#(old_instructions, old_context)), Some(#(instructions, context))
      if old_instructions != instructions || old_context != context
    -> {
      use boundary <- result.try(history.snapshot(
        storage.host(runtime.ledger(state.host)),
        state.info.id,
      ))
      case boundary.upper > 0 {
        True -> {
          let #(pinned, head) = case state.pin {
            loop.Pinned(prompt, head) -> #(prompt, head)
            loop.Unpinned -> #(
              conversation.PinnedPrompt(old_instructions, old_context),
              state.prepared_head,
            )
          }
          let baseline = option.unwrap(head, 0)
          let update =
            transcript.note_row(
              "capabilities changed",
              "\nSession capabilities changed. The cached system prompt remains in use until compaction.\n"
                <> changes(old_instructions, instructions)
                <> context_changes(old_context, context)
                <> "\nCall commands.catalog() for the current command and skill catalog.\n",
            )
          use timestamp <- result.try(conversation.append_capability_update(
            runtime.ledger(state.host),
            state.info.id,
            pinned,
            baseline,
            update,
          ))
          let state = session_history.remember(state, [update.0], timestamp)
          Ok(#(
            session_state.State(
              ..state,
              pin: loop.Pinned(pinned, Some(baseline)),
            ),
            "; the cached system prompt remains until compaction",
          ))
        }
        False -> Ok(#(state, ""))
      }
    }
    _, _ -> Ok(#(state, ""))
  }
}
