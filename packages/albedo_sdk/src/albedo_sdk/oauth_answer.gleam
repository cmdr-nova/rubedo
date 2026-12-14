//// What a browser callback or a pasted input means for a sign-in waiting
//// with its `state`: its code, the end of the sign-in, another sign-in's
//// answer, which leaves the wait going, or a paste it cannot take, which
//// asks for another. `oauth_flows` runs the race between the two.

import albedo_bytes/scalars
import albedo_oauth/listener
import albedo_sdk/oauth
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri

/// What a callback or a pasted input means for the sign-in waiting with
/// `state`.
pub type Answer {
  /// The authorization code and the issuer the response named.
  Code(code: String, issuer: Option(String))
  /// The sign-in ends, for this reason.
  Ends(reason: String)
  /// This sign-in's answer, from another authorization server than the one
  /// it recorded: a mix-up (RFC 9207), which ends the sign-in at once.
  Foreign
  /// The answer of another sign-in, or of none: the wait goes on.
  Elsewhere
  /// A paste this sign-in cannot take: the wait goes on, and the person is
  /// told why, in albedo's words, so they can paste again.
  Again(reason: String)
}

/// A callback is this sign-in's only when it carries its state, so another
/// page cannot end the sign-in. When the login names its authorization
/// server, the callback must carry that server's `iss`, or none from a
/// server that did not promise one (RFC 9207 section 2.4): any other, an
/// error as much as a code, is a mix-up. An error's text is bounded before
/// the failure is logged.
pub fn callback_answer(
  query: Dict(String, String),
  state: String,
  issuer: Option(oauth.Issuer),
) -> Answer {
  let issued = case issuer, dict.get(query, "iss") {
    None, _ -> True
    Some(oauth.Issuer(id:, ..)), Ok(named) -> named == id
    Some(oauth.Issuer(promised:, ..)), Error(Nil) -> !promised
  }
  let own = state != "" && dict.get(query, "state") == Ok(state)
  case own, issued, dict.get(query, "error") {
    False, _, _ -> Elsewhere
    True, False, _ -> Foreign
    True, True, Ok(error) -> {
      let detail = case dict.get(query, "error_description") {
        Ok(detail) if detail != "" -> detail
        _ -> error
      }
      Ends("authorization failed: " <> scalars.take(detail, 256))
    }
    True, True, Error(Nil) ->
      case dict.get(query, "code") {
        Ok(code) if code != "" ->
          Code(code, dict.get(query, "iss") |> option.from_result)
        _ -> Elsewhere
      }
  }
}

/// A pasted redirect address or query string is read as the callback it
/// is, under the same rules, so it must carry this sign-in's state and its
/// authorization server's `iss`; one that repeats a parameter is refused.
/// `code#state` and a code alone carry no `iss`, so a sign-in whose server
/// promised one takes neither, and a code alone is taken only when `bare`
/// allows it, for a manual sign-in, whose provider's page may show nothing
/// else. A paste the sign-in cannot take asks for another rather than
/// ending it.
pub fn pasted_answer(
  text: String,
  state: String,
  issuer: Option(oauth.Issuer),
  bare: Bool,
) -> Answer {
  let promised = promises(issuer)
  case parse_input(text) {
    Query(Ok(fields)) -> pasted_query(fields, state, issuer)
    Query(Error(Nil)) -> Again(unreadable)
    Returned(_, _) | BareCode(_) if promised -> Again(whole_address)
    Returned(code, returned) ->
      pasted_query(
        dict.from_list([#("code", code), #("state", returned)]),
        state,
        issuer,
      )
    BareCode("") -> Again("Nothing was pasted. " <> whole_address)
    BareCode(code) if bare -> Code(code, None)
    BareCode(_) ->
      Again("A code alone is taken only by a manual sign-in. " <> whole_address)
  }
}

/// A pasted query read as the callback it is; one that callback would leave
/// to another sign-in asks for another paste.
fn pasted_query(
  fields: Dict(String, String),
  state: String,
  issuer: Option(oauth.Issuer),
) -> Answer {
  case callback_answer(fields, state, issuer) {
    Elsewhere -> Again(missing(fields, state))
    answer -> answer
  }
}

/// Whether the login's authorization server promised an `iss` in each
/// response.
fn promises(issuer: Option(oauth.Issuer)) -> Bool {
  case issuer {
    Some(oauth.Issuer(promised:, ..)) -> promised
    None -> False
  }
}

const whole_address = "Paste the whole address the sign-in page ended on."

const unreadable =
  "The pasted address could not be read, or repeats a parameter. Paste the whole address the sign-in page ended on."

/// Why a pasted answer with these fields is not this sign-in's.
fn missing(fields: Dict(String, String), state: String) -> String {
  case dict.get(fields, "state") {
    Error(Nil) | Ok("") ->
      "The pasted address carries no state. " <> whole_address
    Ok(returned) if returned != state ->
      "The pasted address is another sign-in's. " <> whole_address
    Ok(_) -> "The pasted address carries no code. " <> whole_address
  }
}

/// What was pasted: a redirect address or query string, read as a callback
/// query (Error when it is malformed or repeats a parameter), a code with
/// the state it came back with (`code#state`), or a code alone.
type Input {
  Query(Result(Dict(String, String), Nil))
  Returned(code: String, state: String)
  BareCode(String)
}

/// An address with a scheme and host is read by its query, without its
/// fragment, and a query string starts with `?` or a parameter of the
/// answer; anything else is `code#state` or a code alone.
fn parse_input(text: String) -> Input {
  let text = string.trim(text)
  case uri.parse(text) {
    Ok(uri.Uri(scheme: Some(_), host: Some(_), query:, ..)) ->
      Query(listener.answer_query(option.unwrap(query, "")))
    _ ->
      case query_string(text) {
        Ok(query) -> Query(listener.answer_query(query))
        Error(Nil) ->
          case string.split_once(text, "#") {
            Ok(#(code, state)) -> Returned(code, state)
            Error(Nil) -> BareCode(text)
          }
      }
  }
}

/// `text` as a query string, without a leading `?` or a trailing fragment,
/// when it is one.
fn query_string(text: String) -> Result(String, Nil) {
  let query = case text {
    "?" <> rest -> Ok(rest)
    _ ->
      case
        list.any(["code=", "state=", "error=", "iss="], string.starts_with(
          text,
          _,
        ))
      {
        True -> Ok(text)
        False -> Error(Nil)
      }
  }
  use query <- result.map(query)
  case string.split_once(query, "#") {
    Ok(#(query, _)) -> query
    Error(Nil) -> query
  }
}
