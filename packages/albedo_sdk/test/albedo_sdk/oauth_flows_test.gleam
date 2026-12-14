//// Which answer a waiting sign-in takes: a browser callback only with its
//// own state, an error as much as a code, so another page cannot end it;
//// a pasted address, `code#state` or query string only with its state; and
//// a code alone only in a manual sign-in. Defects: login CSRF through a
//// pasted code, or any page aborting a sign-in. The rules are pure, so the
//// cases are tables; the flow that runs them is covered in
//// apps/albedo/test/albedo/accounts/oauth_test.gleam.

import albedo_sdk/oauth_flows.{Browser, Code, Elsewhere, Ends, Manual}
import gleam/dict
import gleam/list
import gleam/option.{None, Some}

const state = "s1"

fn callback(pairs: List(#(String, String))) -> oauth_flows.Answer {
  oauth_flows.callback_answer(dict.from_list(pairs), state)
}

pub fn a_callback_is_this_sign_ins_only_with_its_state_test() -> Nil {
  assert callback([#("code", "c"), #("state", state)]) == Code("c", None)
  assert callback([#("code", "c"), #("state", state), #("iss", "https://a")])
    == Code("c", Some("https://a"))
  let assert Ends(_) =
    callback([#("error", "access_denied"), #("state", state)])
  let others = [
    [#("error", "access_denied")],
    [#("error", "access_denied"), #("state", "other")],
    [#("error", "access_denied"), #("state", "")],
    [#("code", "c")],
    [#("code", "c"), #("state", "other")],
    [#("code", ""), #("state", state)],
    [],
  ]
  assert list.filter(others, fn(pairs) { callback(pairs) != Elsewhere }) == []
}

pub fn a_pasted_answer_needs_its_state_unless_the_sign_in_is_manual_test() -> Nil {
  let taken = [
    "http://127.0.0.1:9/cb?code=c&state=s1",
    "  http://127.0.0.1:9/cb?state=s1&code=c ",
    "c#s1",
    "?code=c&state=s1",
    "code=c&state=s1",
  ]
  use flow <- list.each([Browser, Manual])
  assert list.filter(taken, fn(text) {
      oauth_flows.pasted_answer(text, state, flow) != Code("c", None)
    })
    == []
  let refused = [
    "http://127.0.0.1:9/cb?code=c",
    "http://127.0.0.1:9/cb?code=c&state=other",
    "c#other",
    "c#",
    "?code=c",
    "code=c",
    "",
  ]
  assert list.filter(refused, fn(text) {
      case oauth_flows.pasted_answer(text, state, flow) {
        Ends(_) -> False
        _ -> True
      }
    })
    == []
  let bare = case oauth_flows.pasted_answer(" c ", state, flow) {
    Code(code, _) -> Ok(code)
    _ -> Error(Nil)
  }
  assert { bare == Ok("c") } == { flow == Manual }
}
