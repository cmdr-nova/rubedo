//// Request-only repair of provider replay. Stored output remains unchanged.

import albedo_json/fields
import albedo_model as types
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/result

/// Send function-call arguments that are a JSON object byte for byte, and any
/// others, broken or not an object, as `{}`. A provider sent them, the tool
/// refused them, and a strict backend would refuse every later request that
/// replays them. Other replay fields and the stored item are left intact.
pub fn repair(item: types.ReplayItem) -> types.ReplayItem {
  let protocol = types.replay_protocol(item)
  let value = types.replay_value(item)
  let repaired = case protocol {
    types.Responses -> {
      use <- fields.require(fields.string(value, "type") == Ok("function_call"))
      repair_arguments(value)
    }
    types.ChatCompletions -> {
      use calls <- result.try(fields.list(value, "tool_calls"))
      use calls <- result.try(repair_calls(calls, False, []))
      put(value, "tool_calls", dynamic.list(calls))
    }
  }
  case repaired {
    Ok(value) -> types.replay_item(protocol, value)
    Error(Nil) -> item
  }
}

fn repair_calls(
  calls: List(Dynamic),
  changed: Bool,
  kept: List(Dynamic),
) -> Result(List(Dynamic), Nil) {
  case calls {
    [] if changed -> Ok(list.reverse(kept))
    [] -> Error(Nil)
    [call, ..rest] -> {
      let repaired = {
        use function <- result.try(fields.object(call, "function"))
        use function <- result.try(repair_arguments(function))
        put(call, "function", function)
      }
      case repaired {
        Ok(call) -> repair_calls(rest, True, [call, ..kept])
        Error(Nil) -> repair_calls(rest, changed, [call, ..kept])
      }
    }
  }
}

fn repair_arguments(object: Dynamic) -> Result(Dynamic, Nil) {
  use arguments <- result.try(fields.string(object, "arguments"))
  case json.parse(arguments, decode.dict(decode.string, decode.dynamic)) {
    Ok(_) -> Error(Nil)
    Error(_) -> put(object, "arguments", dynamic.string("{}"))
  }
}

fn put(object: Dynamic, key: String, value: Dynamic) -> Result(Dynamic, Nil) {
  use object_fields <- result.map(
    fields.object_fields(object) |> result.replace_error(Nil),
  )
  dict.insert(object_fields, key, value)
  |> dict.to_list
  |> list.map(fn(pair) { #(dynamic.string(pair.0), pair.1) })
  |> dynamic.properties
}
