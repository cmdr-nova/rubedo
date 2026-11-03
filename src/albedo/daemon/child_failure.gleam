//// How a child that stopped on an error reads to its parent: a short plain
//// reason instead of the raw provider error, and one line per reason when
//// several children stop together.

import albedo/text_scalars
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Reason {
  Quota
  RateLimit
  Credential
  Timeout
  Unavailable
  Other
}

/// One stopped child, as read back from the letter that reported it. `detail`
/// is the cleaned error, kept only for `Other`.
pub type Entry {
  Entry(agent: String, reason: Reason, detail: String)
}

const other_open = "agent stopped due to an error ("

const other_close = ")."

const last_words_heading = "\n\nLast message before stopping:\n"

const longest_detail = 160

const longest_roster = 12

const quota_markers = [
  "insufficient_quota", "quota", "exhausted", "credit", "billing", "arrearage",
]

const rate_phrases = [
  "rate_limit", "rate limit", "rate-limit", "request limit reached",
  "limit reached", "too many requests", "resource_exhausted",
]

const credential_phrases = [
  "rejected the credential", "rejected this api key",
  "rejected this access token", "rejected the sign-in", "unauthorized",
]

const unavailable_phrases = [
  "overloaded", "connectionerror", "unexpectedend", "connection closed",
]

/// The reason a raw failure string stands for, and for `Other` its cleaned
/// text.
pub fn classify(error: String) -> #(Reason, String) {
  let lower = string.lowercase(error)
  let limited =
    has_status(lower, "429")
    || has_status(lower, "402")
    || contains_any(lower, rate_phrases)
  let lasting = string.replace(lower, "resource_exhausted", "")
  let quota =
    has_status(lower, "402")
    || { limited && contains_any(lasting, quota_markers) }
  case quota, limited {
    True, _ -> #(Quota, "")
    _, True -> #(RateLimit, "")
    _, _ ->
      case failure_reason(lower) {
        Some(reason) -> #(reason, "")
        None -> #(Other, clean(error))
      }
  }
}

fn failure_reason(lower: String) -> Option(Reason) {
  let credential =
    has_status(lower, "401")
    || has_status(lower, "403")
    || contains_any(lower, credential_phrases)
  let timeout =
    string.contains(lower, "timed out") || string.contains(lower, "timeout(")
  let unavailable =
    list.any(["500", "502", "503", "504", "529"], has_status(lower, _))
    || contains_any(lower, unavailable_phrases)
  case credential, timeout, unavailable {
    True, _, _ -> Some(Credential)
    _, True, _ -> Some(Timeout)
    _, _, True -> Some(Unavailable)
    _, _, _ -> None
  }
}

fn contains_any(text: String, needles: List(String)) -> Bool {
  list.any(needles, string.contains(text, _))
}

/// Whether `text` names an HTTP status the way provider errors write one.
fn has_status(text: String, code: String) -> Bool {
  string.starts_with(text, code)
  || contains_any(text, [
    "(" <> code <> ")",
    "(" <> code <> ",",
    "status " <> code,
    "status: " <> code,
    "status=" <> code,
    "http " <> code,
    "error " <> code,
    "\"code\":" <> code,
    "\"code\": " <> code,
  ])
}

/// What the parent reads when one child stops on `error`; `words` is the
/// child's last message, when it wrote one.
pub fn format(error: String, words: Option(String)) -> String {
  let #(reason, detail) = classify(error)
  let head = message(reason, detail)
  case words {
    Some(text) -> head <> last_words_heading <> text
    None -> head
  }
}

fn message(reason: Reason, detail: String) -> String {
  case reason {
    Quota ->
      "agent stopped because its provider's quota does not have enough usage left."
    RateLimit ->
      "agent stopped due to rate limit (its provider does not have enough usage room right now)."
    Credential ->
      "agent stopped because its provider credential was rejected or needs sign-in."
    Timeout -> "agent stopped because its provider timed out."
    Unavailable ->
      "agent stopped because its provider was temporarily unavailable or overloaded."
    Other -> other_open <> detail <> other_close
  }
}

fn group_label(reason: Reason) -> String {
  case reason {
    Quota ->
      "stopped because their provider's quota does not have enough usage left"
    RateLimit -> "stopped due to rate limit"
    Credential -> "stopped due to provider authentication error"
    Timeout -> "stopped due to provider timeout"
    Unavailable ->
      "stopped because their provider was unavailable or overloaded"
    Other -> "stopped due to unknown error"
  }
}

/// Whether a letter body is one `format` wrote.
pub fn is_failure(body: String) -> Bool {
  result.is_ok(parse_body(body))
}

fn parse_body(body: String) -> Result(#(Reason, String), Nil) {
  let head = case string.split_once(body, "\n\n") {
    Ok(#(head, _)) -> head
    Error(_) -> body
  }
  let fixed =
    [Quota, RateLimit, Credential, Timeout, Unavailable]
    |> list.find(fn(reason) { message(reason, "") == head })
  case fixed {
    Ok(reason) -> Ok(#(reason, ""))
    Error(_) ->
      case
        string.starts_with(head, other_open)
        && string.ends_with(head, other_close)
      {
        True ->
          Ok(#(
            Other,
            head
              |> text_scalars.drop(text_scalars.length(other_open))
              |> drop_suffix(other_close),
          ))
        False -> Error(Nil)
      }
  }
}

/// Read a delivered `<mail ...>` letter back into the child it reports.
pub fn parse_letter(text: String) -> Result(Entry, Nil) {
  use #(header, rest) <- result.try(string.split_once(text, "\n"))
  let footer = "\n</mail>"
  use <- bool.guard(!string.ends_with(rest, footer), Error(Nil))
  let body = drop_suffix(rest, footer)
  use #(reason, detail) <- result.map(parse_body(body))
  Entry(sender(header), reason, detail)
}

fn sender(header: String) -> String {
  string.split_once(header, "from=\"")
  |> result.try(fn(parts) { string.split_once(parts.1, "\"") })
  |> result.map(fn(parts) { parts.0 })
  |> result.unwrap("agent")
}

/// One letter for several children that stopped together, grouped by reason
/// in the order they first appear.
pub fn batch(id: String, entries: List(Entry)) -> String {
  let lines =
    entries
    |> list.map(group_key)
    |> list.unique
    |> list.map(fn(key) {
      let members = list.filter(entries, fn(entry) { group_key(entry) == key })
      group_line(key.0, key.1, list.map(members, fn(entry) { entry.agent }))
    })
    |> string.join(", ")
  "<mail id=\""
  <> id
  <> "\" from=\"children\" kind=\"unreviewed\">\n"
  <> "agents stopped together: "
  <> lines
  <> "\n</mail>"
}

fn group_key(entry: Entry) -> #(Reason, String) {
  #(entry.reason, entry.detail)
}

fn group_line(reason: Reason, detail: String, agents: List(String)) -> String {
  let count = int.to_string(list.length(agents)) <> " " <> group_label(reason)
  let names = roster(agents)
  case reason {
    Other -> count <> " (" <> names <> ": " <> detail <> ")"
    _ -> count <> " (" <> names <> ")"
  }
}

fn roster(agents: List(String)) -> String {
  let shown = string.join(list.take(agents, longest_roster), ", ")
  case list.length(agents) - longest_roster {
    extra if extra > 0 -> shown <> " and " <> int.to_string(extra) <> " more"
    _ -> shown
  }
}

/// A raw error as one short line: provider wrappers peeled off and, when the
/// body is JSON, just its message.
fn clean(error: String) -> String {
  let text = case json_message(error) {
    Some(message) -> message
    None -> peel(string.trim(error))
  }
  let line =
    text
    |> string.replace("\n", " ")
    |> string.replace("\r", " ")
    |> string.replace("\t", " ")
    |> string.split(" ")
    |> list.filter(fn(word) { word != "" })
    |> string.join(" ")
  case text_scalars.length(line) > longest_detail {
    True -> text_scalars.take(line, longest_detail - 3) <> "..."
    False -> line
  }
}

fn json_message(error: String) -> Option(String) {
  ["\"message\":\"", "\"message\": \""]
  |> list.find_map(fn(key) { string.split_once(error, key) })
  |> result.map(fn(parts) { parts.1 |> string.to_graphemes |> json_string([]) })
  |> option.from_result
}

fn json_string(chars: List(String), taken: List(String)) -> String {
  case chars {
    [] | ["\"", ..] -> taken |> list.reverse |> string.concat
    ["\\", "n", ..rest] | ["\\", "t", ..rest] ->
      json_string(rest, [" ", ..taken])
    ["\\", char, ..rest] | [char, ..rest] -> json_string(rest, [char, ..taken])
  }
}

fn peel(text: String) -> String {
  let wrappers = [
    "HttpError(", "ProviderError(", "ConnectionError(", "InvalidRequest(",
    "OtherFinish(",
  ]
  case list.find(wrappers, string.starts_with(text, _)) {
    Error(_) -> text
    Ok(wrapper) ->
      text_scalars.drop(text, text_scalars.length(wrapper))
      |> drop_status
      |> drop_closing
      |> unquote
  }
}

fn drop_status(text: String) -> String {
  case string.split_once(text, ", ") {
    Ok(#(head, rest)) ->
      case int.parse(head) {
        Ok(_) -> rest
        Error(_) -> text
      }
    Error(_) -> text
  }
}

fn drop_suffix(text: String, suffix: String) -> String {
  case string.ends_with(text, suffix) {
    True ->
      text_scalars.take(
        text,
        text_scalars.length(text) - text_scalars.length(suffix),
      )
    False -> text
  }
}

fn drop_closing(text: String) -> String {
  drop_suffix(text, ")")
}

fn unquote(text: String) -> String {
  let text = case text {
    "\"" <> rest -> rest
    _ -> text
  }
  drop_suffix(text, "\"")
}
