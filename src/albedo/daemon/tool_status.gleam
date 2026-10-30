import gleam/dynamic/decode
import gleam/json
import gleam/option.{None}

/// Classify a JSON object with a non-null `error`, `ok: false`, or a Python
/// cell status of `error` as failed. All other output is completed.
pub fn classify(output: String) -> String {
  let failed = {
    use error <- decode.optional_field(
      "error",
      None,
      decode.optional(decode.dynamic),
    )
    use ok <- decode.optional_field("ok", True, decode.bool)
    use status <- decode.optional_field("status", "", decode.string)
    decode.success(error != None || !ok || status == "error")
  }
  case json.parse(output, failed) {
    Ok(True) -> "failed"
    _ -> "completed"
  }
}
