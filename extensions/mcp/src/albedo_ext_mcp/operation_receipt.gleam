//// A successful protocol envelope can be a receipt for work, not completion.
//// Even a terminal MCP result cannot certify arbitrary tool-side descendants.

import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode

pub fn terminal(value: Dynamic, modern: Bool) -> Bool {
  case decode.run(value, decode.dict(decode.string, decode.dynamic)) {
    Error(_) -> False
    Ok(fields) ->
      case dict.has_key(fields, "task"), dict.has_key(fields, "taskId") {
        True, _ | _, True -> False
        False, False ->
          case dict.get(fields, "resultType") {
            Error(_) -> !modern
            Ok(value) -> decode.run(value, decode.string) == Ok("complete")
          }
      }
  }
}

pub fn confirmed(outcome: Result(Dynamic, failure), modern: Bool) -> Bool {
  case outcome {
    Ok(value) -> terminal(value, modern)
    Error(_) -> False
  }
}
