//// A gateway reads who sent a model request from its headers. The session id
//// is caller text, so only plain header text may reach the wire.

import albedo_ext_openai/extension

pub fn a_session_request_names_albedo_and_its_session_test() -> Nil {
  assert extension.identity_headers("01a23815-450d-7b3d-b9bc-5aa22fe88afb")
    == [
      #("user-agent", "albedo"),
      #("session-id", "01a23815-450d-7b3d-b9bc-5aa22fe88afb"),
    ]
}

pub fn an_id_that_is_not_plain_header_text_sends_no_session_test() -> Nil {
  let agent_only = [#("user-agent", "albedo")]
  assert extension.identity_headers("") == agent_only
  assert extension.identity_headers("one\r\nx-injected: two") == agent_only
  assert extension.identity_headers("two words") == agent_only
  assert extension.identity_headers("séance") == agent_only
}
