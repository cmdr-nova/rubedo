import albedo_ext_mcp/operation_receipt
import gleam/dynamic/decode
import gleam/json

fn terminal(text: String, modern: Bool) -> Bool {
  let assert Ok(value) = json.parse(text, decode.dynamic)
  operation_receipt.terminal(value, modern)
}

pub fn explicit_terminal_response_test() -> Nil {
  assert terminal("{\"resultType\":\"complete\"}", True)
  assert terminal("{\"content\":[]}", False)
}

pub fn remote_receipt_is_not_completion_test() -> Nil {
  assert !terminal("{\"resultType\":\"pending\"}", True)
  assert !terminal("{\"resultType\":\"input_required\"}", True)
  assert !terminal("{\"resultType\":\"complete\",\"taskId\":\"remote\"}", True)
  assert !terminal("{\"task\":{\"taskId\":\"remote\"}}", False)
  assert !terminal("{\"resultType\":null}", False)
  assert !terminal("{}", True)
  assert !terminal("[]", False)
}
