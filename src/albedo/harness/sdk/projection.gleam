//// Converts durable provider output into the portable model-input subset.
//// Raw replay remains untouched only for the provider/protocol that produced it.

import albedo/harness/sdk/message_content as events
import albedo/harness/sdk/transcript
import albedo/openai_api/replay
import albedo/openai_api/types
import gleam/dict.{type Dict}
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

/// Project newest-first transcript entries for a provider and protocol.
/// The result is also newest-first. Matching native replay is retained;
/// nonportable cross-provider semantics return an error. `repair` rewrites
/// each replay item first; the host chooses it, such as
/// `python_repair.replay_item`.
pub fn for_model(
  newest_first: List(transcript.Entry),
  provider: String,
  protocol: types.Protocol,
  repair: fn(types.ReplayItem) -> types.ReplayItem,
) -> Result(List(types.Input), String) {
  entries_for_model(newest_first, provider, protocol, repair)
  |> result.map(list.map(_, fn(entry) { entry.input }))
}

/// Project newest-first transcript entries for a provider and protocol, keeping
/// each projected item's source timestamp.
pub fn entries_for_model(
  newest_first: List(transcript.Entry),
  provider: String,
  protocol: types.Protocol,
  repair: fn(types.ReplayItem) -> types.ReplayItem,
) -> Result(List(transcript.Entry), String) {
  newest_first
  |> list.reverse
  |> entries_for_model_chronological(provider, protocol, repair)
}

/// Project chronological transcript entries, returning newest-first inputs.
/// Use `for_model` for newest-first source entries. Unfinished output contributes
/// only visible text; unsupported cross-provider replay returns an error.
pub fn for_model_chronological(
  entries: List(transcript.Entry),
  provider: String,
  protocol: types.Protocol,
  repair: fn(types.ReplayItem) -> types.ReplayItem,
) -> Result(List(types.Input), String) {
  entries_for_model_chronological(entries, provider, protocol, repair)
  |> result.map(list.map(_, fn(entry) { entry.input }))
}

/// Project chronological transcript entries while preserving source timestamps.
pub fn entries_for_model_chronological(
  entries: List(transcript.Entry),
  provider: String,
  protocol: types.Protocol,
  repair: fn(types.ReplayItem) -> types.ReplayItem,
) -> Result(List(transcript.Entry), String) {
  project(entries, provider, protocol, repair, [], empty_chat())
}

fn project(
  entries: List(transcript.Entry),
  provider: String,
  protocol: types.Protocol,
  repair: fn(types.ReplayItem) -> types.ReplayItem,
  projected: List(transcript.Entry),
  pending_chat: ChatSemantic,
) -> Result(List(transcript.Entry), String) {
  case entries {
    [] -> flush_chat(projected, pending_chat)
    [entry, ..rest] -> {
      // Both continuations capture this row's position in the walk.
      let ahead = fn(inputs: List(types.Input)) {
        use projected <- result.try(flush_chat(projected, pending_chat))
        let stamped =
          inputs
          |> list.map(fn(input) { transcript.Entry(..entry, input:) })
        project(
          rest,
          provider,
          protocol,
          repair,
          list.append(list.reverse(stamped), projected),
          empty_chat(),
        )
      }
      let carry = fn(chat: ChatSemantic) {
        project(rest, provider, protocol, repair, projected, chat)
      }
      case entry.input {
        types.Replay(item) -> {
          let item = repair(item)
          case
            unfinished(item),
            types.replay_protocol(item) == protocol
            && entry.provider == Some(provider)
          {
            True, _ -> ahead(unfinished_inputs(item))
            False, True -> ahead([types.Replay(item)])
            False, False ->
              case types.replay_protocol(item), protocol {
                types.Responses, types.ChatCompletions ->
                  case response_semantics(item) {
                    Ok(ResponseReasoning(summary)) ->
                      case summary {
                        "" -> carry(pending_chat)
                        _ -> carry(add_text(pending_chat, summary))
                      }
                    Ok(ResponseCall(call)) ->
                      carry(add_call(pending_chat, call))
                    Ok(ResponseText(text)) ->
                      carry(add_text(pending_chat, text))
                    Error(error) -> Error(error)
                  }
                types.Responses, types.Responses -> {
                  use inputs <- result.try(canonical_response(item))
                  ahead(inputs)
                }
                types.ChatCompletions, target -> {
                  use semantics <- result.try(chat_semantics(item))
                  use inputs <- result.try(chat_inputs(semantics, target))
                  ahead(inputs)
                }
              }
          }
        }
        input -> ahead([input])
      }
    }
  }
}

type ResponseSemantic {
  ResponseReasoning(String)
  ResponseText(String)
  ResponseCall(types.ToolCall)
}

fn canonical_response(
  item: types.ReplayItem,
) -> Result(List(types.Input), String) {
  use semantic <- result.try(response_semantics(item))
  case semantic {
    ResponseReasoning("") -> Ok([])
    ResponseReasoning(summary) -> Ok([types.Assistant(summary)])
    ResponseText(text) -> Ok([types.Assistant(text)])
    ResponseCall(call) ->
      response_call(call)
      |> result.map(fn(item) { [types.Replay(item)] })
  }
}

fn response_semantics(
  item: types.ReplayItem,
) -> Result(ResponseSemantic, String) {
  use kind <- result.try(inspect(
    item,
    decode.field("type", decode.string, decode.success),
    "Responses output item type",
  ))
  case kind {
    "reasoning" -> Ok(ResponseReasoning(events.thinking_text(item)))
    "message" -> response_text(item) |> result.map(ResponseText)
    "function_call" -> response_call_semantics(item) |> result.map(ResponseCall)
    other ->
      Error(
        "cannot transfer Responses output item type "
        <> string.inspect(other)
        <> "; its semantics are not portable",
      )
  }
}

fn response_text(item: types.ReplayItem) -> Result(String, String) {
  let decoder = {
    use role <- decode.field("role", decode.string)
    use content <- decode.field("content", decode.list(response_part_decoder()))
    case role {
      "assistant" -> decode.success(string.concat(content))
      _ -> decode.failure("", "assistant response message")
    }
  }
  inspect(item, decoder, "Responses assistant message")
}

fn response_part_decoder() -> decode.Decoder(String) {
  use kind <- decode.field("type", decode.string)
  case kind {
    "output_text" -> {
      use text <- decode.field("text", decode.string)
      decode.success(text)
    }
    "refusal" -> {
      use text <- decode.field("refusal", decode.string)
      decode.success(text)
    }
    other -> decode.failure("", "portable response content part, got " <> other)
  }
}

fn response_call_semantics(
  item: types.ReplayItem,
) -> Result(types.ToolCall, String) {
  inspect(item, replay.function_call_decoder(), "Responses function call")
}

type ChatSemantic {
  ChatSemantic(text: List(String), calls: List(types.ToolCall))
}

fn chat_semantics(item: types.ReplayItem) -> Result(ChatSemantic, String) {
  let decoder = {
    use fields <- decode.then(decode.dict(decode.string, decode.dynamic))
    use _ <- decode.then(reject_chat_semantics(fields))
    use content <- decode.optional_field(
      "content",
      None,
      decode.optional(decode.string),
    )
    use refusal <- decode.optional_field(
      "refusal",
      None,
      decode.optional(decode.string),
    )
    use calls <- decode.optional_field(
      "tool_calls",
      [],
      decode.list(chat_call_decoder()),
    )
    let text =
      list.filter_map([content, refusal], fn(value) {
        case value {
          Some(text) -> Ok(text)
          None -> Error(Nil)
        }
      })
    let summary = case events.thinking_text(item) {
      "" -> []
      text -> [text]
    }
    decode.success(ChatSemantic(list.append(summary, text), calls))
  }
  inspect(item, decoder, "Chat Completions assistant message")
}

fn reject_chat_semantics(
  fields: Dict(String, dynamic.Dynamic),
) -> decode.Decoder(Nil) {
  case
    fields
    |> dict.keys
    |> list.find(fn(name) { !list.contains(replay.portable_fields, name) })
  {
    Ok(name) ->
      decode.failure(Nil, "known portable assistant field, got " <> name)
    Error(_) -> decode.success(Nil)
  }
}

fn chat_call_decoder() -> decode.Decoder(types.ToolCall) {
  use id <- decode.field("id", decode.string)
  use kind <- decode.optional_field("type", "function", decode.string)
  use call <- decode.field("function", {
    use name <- decode.field("name", decode.string)
    use arguments <- decode.field("arguments", decode.string)
    decode.success(#(name, arguments))
  })
  case kind == "function" && id != "" && call.0 != "" {
    True -> decode.success(types.ToolCall(id, call.0, call.1))
    False ->
      decode.failure(
        types.ToolCall(id, call.0, call.1),
        "function tool call with identity",
      )
  }
}

fn empty_chat() -> ChatSemantic {
  ChatSemantic([], [])
}

/// A call joins the message being assembled.
fn add_call(chat: ChatSemantic, call: types.ToolCall) -> ChatSemantic {
  let ChatSemantic(text, calls) = chat
  ChatSemantic(text, [call, ..calls])
}

/// Answer text joins the message being assembled.
fn add_text(chat: ChatSemantic, text: String) -> ChatSemantic {
  let ChatSemantic(texts, calls) = chat
  ChatSemantic([text, ..texts], calls)
}

fn chat_inputs(
  semantic: ChatSemantic,
  protocol: types.Protocol,
) -> Result(List(types.Input), String) {
  let ChatSemantic(text, calls) = semantic
  case protocol {
    types.ChatCompletions ->
      case calls {
        [] -> Ok(list.map(text, types.Assistant))
        _ ->
          chat_message(text, calls)
          |> result.map(fn(item) { [types.Replay(item)] })
      }
    types.Responses -> {
      use tools <- result.try(
        list.try_map(calls, fn(call) {
          response_call(call) |> result.map(types.Replay)
        }),
      )
      Ok(list.append(list.map(text, types.Assistant), tools))
    }
  }
}

fn flush_chat(
  projected: List(transcript.Entry),
  pending: ChatSemantic,
) -> Result(List(transcript.Entry), String) {
  let ChatSemantic(text, calls) = pending
  case text, calls {
    [], [] -> Ok(projected)
    _, _ -> {
      use item <- result.try(chat_message(
        list.reverse(text),
        list.reverse(calls),
      ))
      Ok([
        transcript.Entry(
          types.Replay(item),
          None,
          None,
          None,
          None,
          None,
          False,
        ),
        ..projected
      ])
    }
  }
}

fn chat_message(
  text: List(String),
  calls: List(types.ToolCall),
) -> Result(types.ReplayItem, String) {
  replay_item(
    types.ChatCompletions,
    replay.message(
      case text {
        [] -> json.null()
        text -> json.string(string.concat(text))
      },
      "",
      None,
      calls,
    ),
  )
}

fn response_call(call: types.ToolCall) -> Result(types.ReplayItem, String) {
  replay_item(
    types.Responses,
    json.object([
      #("type", json.string("function_call")),
      #("call_id", json.string(call.id)),
      #("name", json.string(call.name)),
      #("arguments", json.string(call.arguments)),
      #("status", json.string("completed")),
    ]),
  )
}

/// Marks output a turn streamed but never finished. No provider signed or
/// encrypted it, so it is never replayed natively.
const unfinished_field = "albedo_unfinished"

/// The text and thinking a turn streamed before it stopped, as one
/// assistant item the history shows like any other response.
pub fn unfinished_output(
  text: String,
  thinking: String,
) -> Result(types.ReplayItem, String) {
  let fields = [
    #("role", json.string("assistant")),
    #("content", json.string(text)),
    #(unfinished_field, json.bool(True)),
  ]
  replay_item(
    types.ChatCompletions,
    json.object(case thinking {
      "" -> fields
      thinking -> [#("reasoning_content", json.string(thinking)), ..fields]
    }),
  )
}

/// What a model reads of unfinished output: only its text. Its thinking
/// stays in history: Anthropic blocks every later request that carries
/// unsigned reasoning back to the model as `reasoning_extraction`.
fn unfinished_inputs(item: types.ReplayItem) -> List(types.Input) {
  case events.output_text(item) {
    "" -> []
    text -> [types.Assistant(text)]
  }
}

fn unfinished(item: types.ReplayItem) -> Bool {
  types.replay_protocol(item) == types.ChatCompletions
  && types.inspect_item(
    item,
    decode.optional_field(unfinished_field, False, decode.bool, decode.success),
  )
  == Ok(True)
}

fn replay_item(
  protocol: types.Protocol,
  value: json.Json,
) -> Result(types.ReplayItem, String) {
  json.parse(json.to_string(value), types.replay_decoder(protocol))
  |> result.map_error(fn(error) {
    "could not construct portable replay item: " <> string.inspect(error)
  })
}

fn inspect(
  item: types.ReplayItem,
  decoder: decode.Decoder(a),
  context: String,
) -> Result(a, String) {
  types.inspect_item(item, decoder)
  |> result.map_error(fn(error) { context <> ": " <> string.inspect(error) })
}
