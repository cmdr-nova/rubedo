//// Optional server-side Messages state. The caller still owns the full history.

import albedo_env/log
import albedo_model as types
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub fn betas(thread: Option(types.Thread)) -> List(String) {
  case thread {
    None -> []
    Some(_) -> ["message-threads-2026-08-12"]
  }
}

pub fn fields(thread: Option(types.Thread)) -> List(#(String, Json)) {
  case thread {
    None -> []
    Some(types.StartThread) -> [
      #("thread", json.object([#("type", json.string("create"))])),
    ]
    Some(types.ContinueThread(previous)) -> [
      #(
        "thread",
        json.object([
          #("type", json.string("continue")),
          #("previous_message_id", json.string(previous)),
        ]),
      ),
    ]
  }
}

/// The effective thread mode and the messages to send in chronological order.
/// Without an assistant message there is no safe point to split the history.
pub fn select(
  thread: Option(types.Thread),
  messages: List(message),
  is_assistant: fn(message) -> Bool,
) -> #(Option(types.Thread), List(message)) {
  case thread {
    Some(types.ContinueThread(_)) -> suffix(thread, messages, [], is_assistant)
    _ -> #(thread, list.reverse(messages))
  }
}

fn suffix(
  thread: Option(types.Thread),
  remaining: List(message),
  selected: List(message),
  is_assistant: fn(message) -> Bool,
) -> #(Option(types.Thread), List(message)) {
  case remaining {
    [] -> #(Some(types.StartThread), selected)
    [message, ..rest] ->
      case is_assistant(message) {
        True -> #(thread, selected)
        False -> suffix(thread, rest, [message, ..selected], is_assistant)
      }
  }
}

/// Only a continuation can be recovered by replaying history.
pub fn recovery(mode: Option(types.Thread)) -> Option(fn(Int, String) -> Bool) {
  case mode {
    Some(types.ContinueThread(_)) -> Some(recoverable)
    _ -> None
  }
}

/// A continue request may be replayed as a create once, before any events.
pub fn exchange(
  mode: Option(types.Thread),
  send: fn(Option(types.Thread)) -> Result(Option(types.Turn), types.Error),
) -> Result(types.Turn, types.Error) {
  use turn <- result.try(send(mode))
  case turn, mode {
    Some(turn), _ -> Ok(turn)
    None, Some(types.ContinueThread(_)) -> {
      log.debug(
        "Anthropic refused a message thread continuation; replaying full history",
      )
      use turn <- result.try(send(Some(types.StartThread)))
      option.to_result(turn, types.UnexpectedEnd)
    }
    None, _ -> Error(types.UnexpectedEnd)
  }
}

fn recoverable(_status: Int, body: String) -> Bool {
  json.parse(body, decode.at(["error", "details", "error_code"], decode.string))
  |> result.map(string.starts_with(_, "thread_"))
  |> result.unwrap(False)
}
