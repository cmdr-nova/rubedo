//// How the Developer API's refusals read. Google can refuse a bad key with
//// HTTP 400 INVALID_ARGUMENT, which only its typed ErrorInfo tells apart
//// from a malformed request. The defects: a rejected key read as a bad
//// request, so /login is never suggested and rotation keeps the key, or a
//// malformed request read as a rejected key, so a good key is set aside.

import albedo_ext_google_ai_studio/wire
import albedo_model as types

fn body(reason: String) -> String {
  "{\"error\":{\"code\":400,\"message\":\"API key not valid. Please pass a valid API key.\",\"status\":\"INVALID_ARGUMENT\",\"details\":[{\"@type\":\"type.googleapis.com/google.rpc.ErrorInfo\",\"reason\":\""
  <> reason
  <> "\",\"domain\":\"googleapis.com\"}]}}"
}

pub fn an_invalid_key_on_400_is_a_rejected_credential_test() -> Nil {
  let assert types.Refused(types.CredentialRejected, _, _) =
    wire.refusal(400, body("API_KEY_INVALID"))
  Nil
}

pub fn another_400_reason_is_not_a_rejected_credential_test() -> Nil {
  let assert types.Refused(kind, _, _) =
    wire.refusal(400, body("FIELD_VIOLATION"))
  assert kind != types.CredentialRejected
  let assert types.Refused(kind, _, _) =
    wire.refusal(
      400,
      "{\"error\":{\"code\":400,\"message\":\"API_KEY_INVALID in text only\",\"status\":\"INVALID_ARGUMENT\"}}",
    )
  assert kind != types.CredentialRejected
}
