//// Request building, prompt rendering, entry matching, sizing, and outcome
//// formatting helpers for `albedo/model_loop/loop`.

import albedo/history/conversation
import albedo/history/tool_results
import albedo/kernel/result_view as python_view
import albedo/kernel/tool as cell_tool
import albedo/model_loop/repetition
import albedo/runtime
import albedo/runtime/clip_cost
import albedo/session/turn
import albedo/storage/requests
import albedo_bytes/scalars
import albedo_model as types
import albedo_model/refusal
import albedo_model/size
import albedo_sdk/compaction
import albedo_sdk/context_block
import albedo_sdk/extension
import albedo_sdk/message_content
import albedo_sdk/note
import albedo_sdk/store
import albedo_sdk/transcript
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// What a request says before the conversation: the system prompt, how many
/// of its leading bytes every session shares, and the turns that open the
/// conversation.
pub type Prompt {
  Prompt(instructions: String, shared: Int, opening: List(types.Input))
}

/// What the model is told when its turn ended with only reasoning, or
/// nothing at all: gemini-cli nudges the same way.
pub const speechless_nudge =
  "[albedo: your previous response ended with no reply and no tool call, so the user saw nothing. Give your answer now, or call a tool.]"

pub const speechless_retry = "model ended its turn without a reply"

const notes_prompt =
  "These are the notes you have written for yourself in this workspace's memory."

const text_only =
  "This model reads text only, so no image reaches it: show_image, view_diff and view_code raise, and screenshots come back without the picture. Review changes with `git diff` and read code with files.read instead."

/// Opens a summarizer request whose history starts partway through a turn.
const summary_open =
  "The history to summarize begins here, partway through a conversation."

const summary_close =
  "<newly-evicted-history>\nEverything above, after any previous summary, is newly evicted history. Write the summary of it now as your instructions describe. Do not call tools.\n</newly-evicted-history>"

/// Why a turn ended without finishing, with what it said first. A turn
/// names no output limit of its own, so a `LengthLimit` says which one
/// `ceiling` gave `request` and where it came from.
pub fn stopped_message(
  finish: types.Finish,
  output: List(types.ReplayItem),
  ceiling: extension.OutputCeiling,
  request: types.Request,
  endpoint: String,
) -> String {
  let failure = case finish {
    types.ContentFiltered -> "model stopped: its provider filtered the content"
    types.OtherFinish(reason) -> "model stopped: " <> reason
    types.LengthLimit | types.Complete | types.ToolCalls -> "model stopped"
  }
  let failure = case finish, ceiling {
    types.LengthLimit, extension.ModelCeiling(tokens, window, source) ->
      failure
      <> limit_sent(
        tokens,
        window,
        request,
        endpoint,
        "the model's ceiling is " <> int.to_string(tokens) <> " from " <> source,
      )
    types.LengthLimit, extension.FallbackCeiling(window) ->
      failure
      <> limit_sent(
        extension.output_fallback,
        window,
        request,
        endpoint,
        "no output limit in the model list; albedo's fallback of "
          <> int.to_string(extension.output_fallback),
      )
    types.LengthLimit, extension.NoCeiling ->
      failure <> " at the provider's own output limit; albedo sent none"
    types.LengthLimit, extension.ProviderCeiling ->
      failure
      <> " at the provider's own output limit; albedo sends this provider none"
    _, _ -> failure
  }
  let response =
    output
    |> list.map(message_content.output_text)
    |> list.filter(fn(text) { text != "" })
    |> string.join("\n\n")
  case response {
    "" -> failure
    response -> failure <> "\n\n" <> response
  }
}

/// The limit a `LengthLimit` stopped at: `tokens` clamped to the window, then
/// `origin`, where `tokens` came from.
fn limit_sent(
  tokens: Int,
  window: Option(Int),
  request: types.Request,
  endpoint: String,
  origin: String,
) -> String {
  case extension.output_limit(tokens, window, request, endpoint) {
    extension.OutputLimit(sent, False) ->
      " at the "
      <> int.to_string(sent)
      <> "-token output limit albedo sent; "
      <> origin
    extension.OutputLimit(sent, True) ->
      " at the "
      <> int.to_string(sent)
      <> "-token output limit albedo sent, clamped to fit the window: the prompt leaves no more of its "
      <> int.to_string(option.unwrap(window, 0))
      <> " tokens; "
      <> origin
  }
}

pub fn describe(
  upstream: extension.Upstream,
  model: String,
  error: types.Error,
) -> String {
  case error {
    types.Timeout(phase, waited_ms) -> timeout_message(model, phase, waited_ms)
    _ ->
      upstream.explain(error)
      |> option.lazy_unwrap(fn() { refusal.describe(error) })
  }
}

/// A call that timed out on every attempt it was allowed.
fn timeout_message(
  model: String,
  phase: types.TimeoutPhase,
  waited_ms: Int,
) -> String {
  let seconds = int.to_string(waited_ms / 1000) <> " s"
  case phase {
    types.AwaitingFirstEvent ->
      model
      <> " produced no output for "
      <> seconds
      <> " after the provider accepted the request; it may be thinking past the timeout. Try a lower effort, or retry"
    types.Streaming ->
      model
      <> " stopped streaming for "
      <> seconds
      <> "; try a lower effort, or retry"
    types.Connecting | types.AwaitingHeaders ->
      "the provider request timed out "
      <> types.phase_name(phase)
      <> " ("
      <> seconds
      <> ") on every attempt"
  }
}

pub fn retryable(error: types.Error) -> Bool {
  case error {
    types.ConnectionError(_)
    | types.Timeout(..)
    | types.UnexpectedEnd
    | types.Refused(types.Unavailable, ..) -> True
    _ -> False
  }
}

pub fn accepted_timeout(error: types.Error) -> Bool {
  case error {
    types.Timeout(phase, _) -> types.accepted(phase)
    _ -> False
  }
}

pub fn speechless_message(model: String) -> String {
  model
  <> " ended its turn without a reply or a tool call, even when asked again; send a message to continue"
}

/// Whether a completed turn said nothing the user can read and called no
/// tool: Gemini routes sometimes stop after thinking alone.
pub fn speechless(turn: types.Turn) -> Bool {
  turn.tool_calls == []
  && turn.finish == types.Complete
  && list.all(turn.output, fn(item) {
    case message_content.visible_assistant_text(types.Replay(item)) {
      Some(text) -> string.trim(text) == ""
      None -> True
    }
  })
}

/// What a reply shows a reader: its visible text, without reasoning.
pub fn visible_text(turn: types.Turn) -> String {
  turn.output
  |> list.filter_map(fn(item) {
    message_content.visible_assistant_text(types.Replay(item))
    |> option.to_result(Nil)
  })
  |> string.join("")
}

pub fn external_answer(
  is_external: Bool,
  is_quieted: Bool,
  output: List(types.ReplayItem),
) -> Option(String) {
  use <- bool.guard(when: !is_external || is_quieted, return: None)
  let text =
    output
    |> list.map(types.Replay)
    |> list.filter_map(fn(item) {
      case message_content.assistant_phase(item, Some("final")) {
        Some("final") ->
          message_content.visible_assistant_text(item)
          |> option.to_result(Nil)
        _ -> Error(Nil)
      }
    })
    |> string.join("\n\n")
  case string.trim(text) {
    "" -> None
    _ -> Some(text)
  }
}

pub fn forward_stream_event(
  gate: Option(turn.Request),
  event: types.Event,
  on_event: fn(types.Event) -> types.Control,
  progress_event: fn(Int, types.Event) -> types.Control,
  attempt: Int,
) -> types.Control {
  case allow_stream_event(gate, event) {
    False -> types.Stop
    True ->
      case on_event(event) {
        types.Continue -> progress_event(attempt, event)
        types.Stop -> types.Stop
      }
  }
}

pub fn claim_stream_result(
  gate: Option(turn.Request),
  streamed: Result(types.Turn, types.Error),
) -> Result(types.Turn, types.Error) {
  case gate {
    Some(gate) ->
      case turn.claim_request(gate, fn() { has_output(streamed) }) {
        True -> streamed
        False -> Error(types.Cancelled)
      }
    None -> streamed
  }
}

fn allow_stream_event(gate: Option(turn.Request), event: types.Event) -> Bool {
  case gate, event {
    Some(gate), types.TextDelta(_, _, text)
    | Some(gate), types.ThinkingDelta(text)
    -> text == "" || turn.claim_request(gate, fn() { True })
    Some(gate), types.ArgumentsDelta(..) ->
      turn.claim_request(gate, fn() { True })
    _, _ -> True
  }
}

pub fn has_output(outcome: Result(types.Turn, types.Error)) -> Bool {
  case outcome {
    Ok(turn) ->
      turn.tool_calls != []
      || list.any(turn.output, fn(item) {
        message_content.output_text(item) != ""
        || message_content.thinking_text(item) != ""
      })
    Error(_) -> False
  }
}

/// The cell a python call ran, for the repetition watch: its code and the
/// bindings its saved trace says it called.
pub fn ran_cell(
  call: types.ToolCall,
  saved: Option(Dynamic),
) -> Result(repetition.Cell, Nil) {
  case call.name {
    name if name == cell_tool.name -> {
      use code <- result.map(
        json.parse(
          call.arguments,
          decode.field("code", decode.string, decode.success),
        )
        |> result.replace_error(Nil),
      )
      let calls = case saved {
        Some(trace) ->
          decode.run(trace, decode.at(["calls"], decode.list(decode.string)))
          |> result.unwrap([])
        None -> []
      }
      repetition.Cell(code, calls)
    }
    _ -> Error(Nil)
  }
}

/// The note that tells the model, and the user who sees it in the
/// transcript, that the turn's steps keep repeating.
pub fn repeating(
  repeated: Option(repetition.Repeated),
) -> List(#(types.Input, transcript.Kind)) {
  case repeated {
    None -> []
    Some(repeated) -> [
      transcript.note_row("repetition", repetition.note(repeated)),
    ]
  }
}

/// A call that did not run, answered in the JSON shape tools report errors in.
pub fn refused(call: types.ToolCall, message: String) -> types.Input {
  types.ToolOutput(
    call.id,
    json.to_string(json.object([#("error", json.string(message))])),
    [],
  )
}

pub fn kernel_prompt(kernel: runtime.Prepared) -> Prompt {
  prompt_of(runtime.instructions(kernel), runtime.context(kernel))
}

/// `instructions`, which every session shares, then the workspace's context
/// blocks. The memory snapshot opens the conversation instead, as the notes
/// the model wrote for itself: it reads them in its own voice, and a memory
/// that changed leaves the system prompt cached.
fn prompt_of(
  instructions: String,
  context: List(context_block.ContextBlock),
) -> Prompt {
  let #(notes, blocks) =
    list.partition(context, fn(block) { block.name == "memory" })
  let opening =
    list.map(notes, fn(block) {
      let context_block.ContextBlock(_, body) = block
      [
        types.User(notes_prompt),
        types.Assistant("<memory.md>\n" <> body <> "\n</memory.md>"),
      ]
    })
    |> list.flatten
  Prompt(
    instructions <> context_text(blocks),
    string.code_unit_size(instructions),
    opening,
  )
}

/// The prompt's text, as compaction counts it against the window.
pub fn prompt_text(prompt: Prompt) -> String {
  prompt.instructions <> input_text(prompt.opening)
}

fn context_text(context: List(context_block.ContextBlock)) -> String {
  context
  |> list.map(context_block.render)
  |> string.join("\n\n")
  |> fn(text) {
    case text {
      "" -> ""
      _ -> "\n\n" <> text
    }
  }
}

/// The turn that closes a summarizer request: everything before it is the
/// history being folded.
fn input_text(context: List(types.Input)) -> String {
  context
  |> list.filter_map(fn(input) {
    case input {
      types.User(text) | types.Assistant(text) -> Ok(text)
      _ -> Error(Nil)
    }
  })
  |> string.join("\n\n")
  |> fn(text) {
    case text {
      "" -> ""
      _ -> "\n\n" <> text
    }
  }
}

/// `instructions` and `history` as a model held to `images` reads them. A
/// model that takes no images is told so up front, and each image becomes a
/// note in its message. Only the request changes; the transcript keeps the
/// images for a model that reads them.
fn readable(
  images: types.ImageLimits,
  instructions: String,
  history: List(types.Input),
) -> #(String, List(types.Input)) {
  let history = list.map(history, types.readable_input(images, _))
  case images.max_images {
    Some(0) -> #(instructions <> "\n\n" <> text_only, history)
    _ -> #(instructions, history)
  }
}

/// A live session keeps the system prompt it was cached with after its
/// capabilities change; the change reaches the model as a transcript update
/// instead. `head` is how many original inputs compaction had replaced when
/// the pin was first used, so a new compaction, which invalidates the cache
/// anyway, can drop the pin.
pub type Pin {
  Unpinned
  Pinned(prompt: conversation.PinnedPrompt, head: Option(Int))
}

/// The prompt a request carries: the pinned one while a pin holds, else the
/// kernel's current one.
pub fn prompt_for(pin: Pin, kernel: runtime.Prepared) -> Prompt {
  case pin {
    Pinned(prompt, _) -> prompt_of(prompt.instructions, prompt.context)
    Unpinned -> kernel_prompt(kernel)
  }
}

/// The pin a request for `history`, projected from `original`, is sent
/// under. Strategies may rebuild recap text every request, but the count of
/// original inputs they stand in for only grows when compaction runs, so a
/// pin's first request records that count and a later, larger one drops it.
pub fn settled(
  pin: Pin,
  original: List(types.Input),
  history: List(types.Input),
) -> Pin {
  case pin {
    Unpinned -> Unpinned
    Pinned(prompt, baseline) -> {
      let head =
        list.length(original) - compaction.common_suffix(original, history)
      case baseline {
        None -> Pinned(prompt, Some(head))
        Some(previous) if previous == head -> pin
        Some(_) -> Unpinned
      }
    }
  }
}

/// `entries` as a model held to `images` reads them, and the tool output
/// views to reuse for the turn's next request.
pub fn request_entries(
  entries: List(transcript.Entry),
  images: types.ImageLimits,
  rendered: python_view.Rendered,
) -> #(List(types.Input), python_view.Rendered) {
  let #(stamped, rendered) = python_view.request_entries(entries, rendered)
  #(list.map(stamped, types.readable_input(images, _)), rendered)
}

pub fn request_for(
  model: String,
  effort: Option(types.Effort),
  kernel: runtime.Prepared,
  images: types.ImageLimits,
  prompt: Prompt,
  rendered: python_view.Rendered,
  history: List(transcript.Entry),
) -> types.Request {
  let #(inputs, _) = request_entries(history, images, rendered)
  rendered_request(model, effort, kernel, images, prompt, inputs)
}

fn projected_history(
  entries: List(transcript.Entry),
  original: List(types.Input),
  projected: List(types.Input),
  original_view: List(types.Input),
  images: types.ImageLimits,
  rendered: python_view.Rendered,
) -> #(List(transcript.Entry), List(types.Input)) {
  use <- bool.guard(when: projected == original, return: #(
    entries,
    original_view,
  ))
  let matched = match_entries(entries, projected)
  let #(view, _) = request_entries(matched, images, rendered)
  #(matched, view)
}

fn rendered_request(
  model: String,
  effort: Option(types.Effort),
  kernel: runtime.Prepared,
  images: types.ImageLimits,
  prompt: Prompt,
  history: List(types.Input),
) -> types.Request {
  let history = list.append(prompt.opening, history)
  let #(instructions, history) = readable(images, prompt.instructions, history)
  types.Request(
    model,
    Some(instructions),
    tool_results.pair(history),
    runtime.tools(kernel),
    None,
    types.Options(
      ..types.defaults,
      effort: effort,
      shared_instructions: prompt.shared,
    ),
  )
}

/// A request and what building it read.
pub type Built {
  Built(
    request: types.Request,
    prefix: requests.Prefix,
    /// The unprojected history as the model reads it.
    original_view: List(types.Input),
    /// The entries the request's history came from, oldest first.
    sent: List(transcript.Entry),
    /// Tool output views for the turn's next request to reuse.
    rendered: python_view.Rendered,
  )
}

/// The request `prompt` and `prepared` make of `entries`, oldest first.
pub fn build(
  model: String,
  effort: Option(types.Effort),
  kernel: runtime.Prepared,
  images: types.ImageLimits,
  prompt: Prompt,
  entries: List(transcript.Entry),
  prepared: compaction.Prepared,
  rendered: python_view.Rendered,
) -> Built {
  let original = list.map(entries, fn(entry) { entry.input })
  let #(original_view, rendered) = request_entries(entries, images, rendered)
  let #(sent, view) =
    projected_history(
      entries,
      original,
      prepared.inputs,
      original_view,
      images,
      rendered,
    )
  let request = rendered_request(model, effort, kernel, images, prompt, view)
  Built(
    request,
    request_prefix(request, original_view, prepared.observation),
    original_view,
    sent,
    rendered,
  )
}

/// The request's prefix identity: its head, and the projection that stands in
/// for the history compaction replaced.
pub fn request_prefix(
  request: types.Request,
  original: List(types.Input),
  observation: Option(compaction.Observation),
) -> requests.Prefix {
  requests.prefix(
    option.unwrap(request.instructions, ""),
    request.tools,
    request.input,
    original,
    option.map(observation, fn(observation) { observation.strategy }),
  )
}

pub fn request_source(upstream: extension.Upstream, model: String) -> String {
  string.join(
    [types.protocol_name(upstream.protocol), upstream.endpoint, model],
    ":",
  )
}

/// Newest-first `inputs` with each newest-first batch unshifted ahead of it,
/// earliest batch last.
pub fn unshift(inputs: List(a), batches: List(List(a))) -> List(a) {
  list.fold(batches, inputs, fn(accumulated, batch) {
    list.append(list.reverse(batch), accumulated)
  })
}

pub fn stamped_entries(
  inputs: List(types.Input),
  timestamp: Option(Int),
) -> List(transcript.Entry) {
  list.map(inputs, transcript.Entry(_, timestamp, None, None, None, None, True))
}

/// Re-attach `original`'s timestamps to `kept` inputs produced by compaction,
/// matching the retained suffix verbatim first so duplicate messages map to
/// their kept instance, and scanning forward for any earlier kept items.
pub fn match_entries(
  original: List(transcript.Entry),
  kept: List(types.Input),
) -> List(transcript.Entry) {
  let original_inputs = list.map(original, fn(entry) { entry.input })
  let suffix = compaction.common_suffix(original_inputs, kept)
  let prefix_len = list.length(kept) - suffix
  let orig_prefix_len = list.length(original) - suffix
  let matched_prefix =
    scan_entries(
      list.take(original, orig_prefix_len),
      list.take(kept, prefix_len),
      [],
    )
  list.append(matched_prefix, list.drop(original, orig_prefix_len))
}

fn scan_entries(
  original: List(transcript.Entry),
  kept: List(types.Input),
  acc: List(transcript.Entry),
) -> List(transcript.Entry) {
  case kept {
    [] -> list.reverse(acc)
    [input, ..rest_kept] ->
      case drop_until(original, input) {
        Some(#(matched, rest_orig)) ->
          scan_entries(rest_orig, rest_kept, [matched, ..acc])
        None ->
          scan_entries(original, rest_kept, [
            transcript.Entry(input, None, None, None, None, None, False),
            ..acc
          ])
      }
  }
}

fn drop_until(
  entries: List(transcript.Entry),
  target: types.Input,
) -> Option(#(transcript.Entry, List(transcript.Entry))) {
  case entries {
    [] -> None
    [head, ..tail] if head.input == target -> Some(#(head, tail))
    [_, ..tail] -> drop_until(tail, target)
  }
}

pub fn display_text(items: List(types.Input)) -> String {
  items
  |> list.map(fn(input) {
    case input {
      types.User(text) -> text
      types.UserImage(text, _) -> text <> "\n[image omitted from this view]"
      types.ToolOutput(id, _, _) -> "[tool output " <> id <> " omitted]"
      input ->
        option.unwrap(
          message_content.visible_assistant_text(input),
          "[assistant tool call omitted]",
        )
    }
  })
  |> string.join("\n\n")
  |> bounded(20_000, "\n[remainder omitted]")
}

/// Truncated views of oversized text: `limit` scalars, then why it ends.
pub fn bounded(text: String, limit: Int, note: String) -> String {
  use <- bool.guard(when: scalars.length(text) <= limit, return: text)
  scalars.take(text, limit) <> note
}

/// Projection can split one durable row into several inputs. Its reported
/// tokens cannot price any one of the parts.
pub fn sizing_history(entries: List(transcript.Entry)) -> List(compaction.Row) {
  let counts =
    list.fold(entries, dict.new(), fn(counts, entry) {
      case entry.source {
        Some(source) ->
          dict.upsert(counts, source, fn(count) { option.unwrap(count, 0) + 1 })
        None -> counts
      }
    })
  list.map(entries, fn(entry) {
    let source = case entry.source {
      Some(source) ->
        case dict.get(counts, source) {
          Ok(1) -> Some(source)
          _ -> None
        }
      None -> None
    }
    compaction.Row(entry.input, source)
  })
}

/// Each of `inputs` as reported usage priced the row it came from, else
/// estimated.
pub fn row_sizes(
  ledger: store.Store,
  session: String,
  route: size.Route,
  rows: List(compaction.Row),
) -> List(size.Size) {
  let source_seq = fn(row: compaction.Row) {
    case row.source {
      Some(transcript.SourceRef(origin, seq)) if origin == session -> Ok(seq)
      _ -> Error(Nil)
    }
  }
  let asked = list.filter_map(rows, source_seq)
  let costs = case asked {
    [] -> dict.new()
    _ -> requests.row_costs(ledger, session, asked) |> result.unwrap(dict.new())
  }
  list.map(rows, fn(row) {
    case source_seq(row) |> result.try(dict.get(costs, _)) {
      Ok(tokens) -> size.Measured(tokens, size.ReportedUsage)
      Error(Nil) -> size.estimate(route, [row.input])
    }
  })
}

/// The request a turn would send now, under its own prompt, tools, tool
/// choice and cache marks, with the summary or a hook's question asked for
/// in a note from `origin` at its end.
pub fn replayed_summary(
  model: String,
  effort: Option(types.Effort),
  prepared: runtime.Prepared,
  images: types.ImageLimits,
  prompt: Prompt,
  rendered: python_view.Rendered,
  current: List(transcript.Entry),
  origin: String,
  instructions: String,
) -> types.Request {
  request_for(
    model,
    effort,
    prepared,
    images,
    prompt,
    rendered,
    list.append(
      current,
      stamped_entries([types.User(note.wrap(origin, instructions))], None),
    ),
  )
}

/// A summarizer request of its own.
pub fn separate_summary(
  model: String,
  prepared: runtime.Prepared,
  images: types.ImageLimits,
  rendered: python_view.Rendered,
  previous: Option(String),
  evicted: List(transcript.Entry),
  instructions: String,
  task: Option(String),
) -> types.Request {
  let opening = case previous {
    Some(previous) ->
      stamped_entries(
        [
          types.User(
            "<previous-summary>\n" <> previous <> "\n</previous-summary>",
          ),
        ],
        None,
      )
    None -> []
  }
  let kept_evicted =
    list.filter(evicted, fn(entry) { !compaction.superseded_note(entry.input) })
  let history =
    list.flatten([
      opening,
      kept_evicted,
      case task {
        Some(task) ->
          stamped_entries([types.User(note.wrap("compaction", task))], None)
        None -> []
      },
      stamped_entries([types.User(summary_close)], None),
    ])
  let base =
    request_for(
      model,
      Some(types.Medium),
      prepared,
      images,
      Prompt(instructions, 0, []),
      rendered,
      history,
    )
  types.Request(
    ..base,
    input: summary_inputs(base.input),
    options: types.Options(
      ..base.options,
      tool_choice: Some(types.NoTool),
      cache: False,
    ),
  )
}

/// A summarizer request's paired inputs, opening with a user turn. Its rows
/// are a slice of the transcript that can start partway through a turn: on a
/// call, or on a result whose call an earlier slice holds, which pairing
/// drops. Providers refuse a conversation that opens on the model's turn;
/// Gemini wants a function call right after a user turn or a function
/// response.
pub fn summary_inputs(paired: List(types.Input)) -> List(types.Input) {
  case list.first(paired) |> result.map(compaction.is_user) {
    Ok(False) -> [types.User(note.wrap("compaction", summary_open)), ..paired]
    _ -> paired
  }
}

/// The request a turn call sends for `original`, the chronological history,
/// and its prefix identity, built as a turn builds it but projected under the
/// strategy's saved state without ever compacting: building it writes
/// nothing and calls no model. Whether it is the request an earlier call
/// sent is for the caller to judge, by comparing their prefix identities.
pub fn rebuild(
  host: runtime.Runtime,
  kernel: runtime.Prepared,
  model: String,
  effort: Option(types.Effort),
  pin: Pin,
  upstream: extension.Upstream,
  original: List(transcript.Entry),
) -> Result(#(types.Request, requests.Prefix), String) {
  rebuild_observed(
    host,
    kernel,
    model,
    effort,
    pin,
    upstream,
    original,
    None,
    None,
  )
  |> result.map(fn(rebuilt) { #(rebuilt.0, rebuilt.1) })
}

/// `rebuild` with what the strategy observed preparing the request, which an
/// inspector shows beside it. `reported` is the input the provider reported
/// for the request being rebuilt, when the caller knows it: the observation
/// then sizes it by that number instead of an estimate.
pub fn rebuild_observed(
  host: runtime.Runtime,
  kernel: runtime.Prepared,
  model: String,
  effort: Option(types.Effort),
  pin: Pin,
  upstream: extension.Upstream,
  original_entries: List(transcript.Entry),
  reported: Option(Int),
  history_upper: Option(Int),
) -> Result(
  #(types.Request, requests.Prefix, Option(compaction.Observation)),
  String,
) {
  let original = list.map(original_entries, fn(entry) { entry.input })
  let project = fn(sizing) {
    runtime.project_view_scoped(
      host,
      kernel,
      model,
      request_source(upstream, model),
      Some(upstream),
      prompt_text(prompt_for(pin, kernel)),
      original,
      sizing,
      history_upper,
    )
  }
  use prepared <- result.try(project(None))
  // The reported input measured the projection that call sent, and nothing
  // else a strategy sizes while projecting (the prompt alone, a candidate
  // fold): those stay estimated, so projecting again sizes them apart.
  use prepared <- result.map(case reported {
    None -> Ok(prepared)
    Some(tokens) -> {
      let estimated =
        compaction.estimated_sizing(
          clip_cost.route(upstream.endpoint, model, upstream.images),
          prompt_text(prompt_for(pin, kernel)),
          runtime.tools(kernel),
        )
      project(Some(
        compaction.Sizing(..estimated, request: fn(inputs) {
          case inputs == prepared.inputs {
            True -> size.total([size.Measured(tokens, size.ReportedUsage)])
            False -> estimated.request(inputs)
          }
        }),
      ))
    }
  })
  let built =
    build(
      model,
      effort,
      kernel,
      upstream.images,
      prompt_for(settled(pin, original, prepared.inputs), kernel),
      original_entries,
      prepared,
      python_view.fresh(),
    )
  #(built.request, built.prefix, prepared.observation)
}
