//// The Erlang half of the process-wide registration check. glinter reads only
//// Gleam, so this scans the `.erl` and `.hrl` files under the SDK, the
//// extensions, and each workspace package's `src/` for calls to the
//// facilities in `albedo_lint/registrations`.
//// It is a text scan. Comments, strings, and character literals are blanked
//// first so they cannot match. A quoted atom reads as its name. `ets:new`
//// counts only when `named_table` appears in its argument list, and an OTP
//// start only when its first argument is a `{local, _}`, `{global, _}`, or
//// `{via, _, _}` name. `apply/3`, `erlang:apply/3`, and a `{M, F, [Args]}`
//// tuple such as a child spec's start count as the call they name when the
//// module and function are literal atoms.
////
//// `albedo-lint --erlang-registrations --project DIR` runs it. It also fails
//// on `.erl` and `.hrl` allow-list entries that match nothing, so a removed
//// use takes its exemption with it.

import albedo_lint/index
import albedo_lint/registrations.{type Allowed}
import gleam/int
import gleam/list
import gleam/string
import simplifile

/// A call outside the allow-list, or an allow-list entry that matches nothing.
pub type Finding {
  Unreviewed(path: String, line: Int, target: String)
  Stale(entry: Allowed)
}

/// Check every Erlang file in scope under the project root.
pub fn check(root: String, entries: List(Allowed)) -> List(Finding) {
  let prefix = case string.ends_with(root, "/") {
    True -> root
    False -> root <> "/"
  }
  let package_sources =
    index.workspace_packages(prefix)
    |> list.map(fn(package) { package <> "/src" })
  let found =
    list.flat_map(
      [
        "src/albedo/harness/sdk",
        "src/albedo/harness/extensions",
        ..package_sources
      ],
      fn(directory) {
        case simplifile.get_files(prefix <> directory) {
          Ok(files) -> files
          Error(_) -> []
        }
      },
    )
    |> list.filter(erlang_file)
    |> list.sort(string.compare)
    |> list.flat_map(fn(file) {
      let path = string.drop_start(file, string.length(prefix))
      case simplifile.read(file) {
        Ok(source) ->
          calls(source)
          |> list.map(fn(call) { #(path, call.0, call.1) })
        Error(_) -> []
      }
    })
  let unreviewed =
    list.filter_map(found, fn(call) {
      let #(path, target, line) = call
      case registrations.allowed(entries, path, target) {
        True -> Error(Nil)
        False -> Ok(Unreviewed(path:, line:, target:))
      }
    })
  let stale =
    entries
    |> list.filter(fn(entry) { erlang_file(entry.path) })
    |> list.filter(fn(entry) {
      !list.any(found, fn(call) {
        call.0 == entry.path && call.1 == entry.target
      })
    })
    |> list.map(Stale)
  list.append(unreviewed, stale)
}

pub fn describe(finding: Finding) -> String {
  case finding {
    Unreviewed(path:, line:, target:) ->
      path
      <> ":"
      <> int.to_string(line)
      <> ": "
      <> target
      <> " reaches a process-wide registration. Pass a capability or handle in the context instead. Caches, single-flight claims, subscriptions, locks, and handle names may be added to the reviewed allow-list in tools/lint/src/albedo_lint/registrations.gleam."
    Stale(entry:) ->
      entry.path
      <> ": the allow-list entry for "
      <> entry.target
      <> " matches no call. Delete it from tools/lint/src/albedo_lint/registrations.gleam."
  }
}

fn erlang_file(path: String) -> Bool {
  string.ends_with(path, ".erl") || string.ends_with(path, ".hrl")
}

/// Each registration call in an Erlang source, as `module:function` and the
/// line it starts on.
pub fn calls(source: String) -> List(#(String, Int)) {
  source
  |> string.replace("\r\n", "\n")
  |> strip
  |> tokens
  |> scan([])
}

/// The source with comments, strings, and character literals blanked, and
/// each quoted atom replaced by its name. A quoted atom whose name is not a
/// plain word becomes `0`, which matches nothing. Line breaks stay so line
/// numbers survive.
fn strip(source: String) -> String {
  string.to_graphemes(source)
  |> code([])
  |> list.reverse
  |> string.concat
}

fn code(characters: List(String), kept: List(String)) -> List(String) {
  case characters {
    [] -> kept
    ["%", ..rest] -> comment(rest, kept)
    ["\"", ..rest] -> string_literal(rest, [" ", ..kept])
    ["'", ..rest] -> quoted_atom(rest, [], kept)
    ["$", "\\", _, ..rest] | ["$", _, ..rest] -> code(rest, ["0", ..kept])
    [character, ..rest] -> code(rest, [character, ..kept])
  }
}

fn comment(characters: List(String), kept: List(String)) -> List(String) {
  case characters {
    [] -> kept
    ["\n", ..rest] -> code(rest, ["\n", ..kept])
    [_, ..rest] -> comment(rest, kept)
  }
}

fn string_literal(
  characters: List(String),
  kept: List(String),
) -> List(String) {
  case characters {
    [] -> kept
    ["\\", "\n", ..rest] | ["\n", ..rest] ->
      string_literal(rest, ["\n", ..kept])
    ["\\", _, ..rest] -> string_literal(rest, kept)
    ["\"", ..rest] -> code(rest, [" ", ..kept])
    [_, ..rest] -> string_literal(rest, kept)
  }
}

/// Reads a quoted atom up to its closing quote. `name` holds its characters
/// in reverse, with escapes kept so they disqualify the name.
fn quoted_atom(
  characters: List(String),
  name: List(String),
  kept: List(String),
) -> List(String) {
  case characters {
    [] -> kept
    ["\\", escaped, ..rest] -> quoted_atom(rest, [escaped, "\\", ..name], kept)
    ["'", ..rest] -> code(rest, [atom_name(list.reverse(name)), ..kept])
    [character, ..rest] -> quoted_atom(rest, [character, ..name], kept)
  }
}

fn atom_name(name: List(String)) -> String {
  case name != [] && list.all(name, word_character) {
    True -> " " <> string.concat(name) <> " "
    False ->
      " 0"
      <> string.concat(list.filter(name, fn(character) { character == "\n" }))
      <> " "
  }
}

type Token {
  Word(text: String, line: Int)
  Mark(text: String, line: Int)
}

fn tokens(stripped: String) -> List(Token) {
  string.to_graphemes(stripped)
  |> tokenize(1, "", [])
  |> list.reverse
}

fn tokenize(
  characters: List(String),
  line: Int,
  word: String,
  found: List(Token),
) -> List(Token) {
  case characters {
    [] -> flush(word, line, found)
    [character, ..rest] ->
      case word_character(character) {
        True -> tokenize(rest, line, word <> character, found)
        False -> {
          let found = flush(word, line, found)
          case character {
            "\n" -> tokenize(rest, line + 1, "", found)
            " " | "\t" -> tokenize(rest, line, "", found)
            _ -> tokenize(rest, line, "", [Mark(character, line), ..found])
          }
        }
      }
  }
}

fn flush(word: String, line: Int, found: List(Token)) -> List(Token) {
  case word {
    "" -> found
    _ -> [Word(word, line), ..found]
  }
}

fn word_character(character: String) -> Bool {
  string.contains(
    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_@",
    character,
  )
}

fn scan(
  remaining: List(Token),
  found: List(#(String, Int)),
) -> List(#(String, Int)) {
  case remaining {
    [] -> list.reverse(found)
    // apply/3 with literal atoms makes the call it names. Its arguments
    // follow as a list.
    [
      Word("erlang", line),
      Mark(":", _),
      Word("apply", _),
      Mark("(", _),
      Word(module, _),
      Mark(",", _),
      Word(function, _),
      Mark(",", _),
      ..rest
    ]
    | [
        Word("apply", line),
        Mark("(", _),
        Word(module, _),
        Mark(",", _),
        Word(function, _),
        Mark(",", _),
        ..rest
      ] ->
      scan(rest, list.append(literal_call(module, function, line, rest), found))
    // A `{Module, Function, Arguments}` tuple, such as a child spec's start,
    // makes the call it names.
    [
      Mark("{", _),
      Word(module, line),
      Mark(",", _),
      Word(function, _),
      Mark(",", _),
      Mark("[", _) as open,
      ..rest
    ] ->
      scan(
        rest,
        list.append(literal_call(module, function, line, [open, ..rest]), found),
      )
    [Word(module, line), Mark(":", _), Word(function, _), ..rest] ->
      scan(rest, list.append(call(module, function, line, rest), found))
    [Word("registered", line), Mark("(", _), Mark(")", _), ..rest] ->
      scan(rest, [#("erlang:registered", line), ..found])
    [Word(function, line), Mark("(", _), ..rest] ->
      case function {
        "register" | "unregister" | "whereis" ->
          scan(rest, [#("erlang:" <> function, line), ..found])
        _ -> scan(rest, found)
      }
    [_, ..rest] -> scan(rest, found)
  }
}

/// The registration a call to `module:function` makes, given the tokens that
/// start at its argument list.
fn call(
  module: String,
  function: String,
  line: Int,
  arguments: List(Token),
) -> List(#(String, Int)) {
  let registers = case module, function {
    "ets", "new" -> names_table(arguments)
    _, _ ->
      registrations.erlang_facility(module, function)
      || {
        registrations.erlang_named_start(module, function)
        && names_process(arguments)
      }
  }
  case registers {
    True -> [#(module <> ":" <> function, line)]
    False -> []
  }
}

/// A call named by atoms in `apply/3` or an MFA tuple. A variable names no
/// call, even when it is spelled like a facility's function.
fn literal_call(
  module: String,
  function: String,
  line: Int,
  arguments: List(Token),
) -> List(#(String, Int)) {
  case atom(module) && atom(function) {
    True -> call(module, function, line, arguments)
    False -> []
  }
}

fn atom(word: String) -> Bool {
  string.contains("abcdefghijklmnopqrstuvwxyz", string.slice(word, 0, 1))
}

/// Whether the argument list that starts these tokens begins with a
/// `{local, _}`, `{global, _}`, or `{via, _, _}` process name.
fn names_process(arguments: List(Token)) -> Bool {
  case arguments {
    [Mark(open, _), Mark("{", _), Word(scope, _), Mark(",", _), ..] ->
      { open == "(" || open == "[" }
      && { scope == "local" || scope == "global" || scope == "via" }
    _ -> False
  }
}

/// Whether the argument list that starts these tokens contains `named_table`.
fn names_table(arguments: List(Token)) -> Bool {
  case arguments {
    [Mark("(", _), ..rest] | [Mark("[", _), ..rest] ->
      contains_named_table(rest, 1)
    _ -> False
  }
}

fn contains_named_table(remaining: List(Token), depth: Int) -> Bool {
  case remaining {
    [] -> False
    [Word("named_table", _), ..] -> True
    [Mark(open, _), ..rest] if open == "(" || open == "[" || open == "{" ->
      contains_named_table(rest, depth + 1)
    [Mark(close, _), ..]
      if depth == 1 && { close == ")" || close == "]" || close == "}" }
    -> False
    [Mark(close, _), ..rest] if close == ")" || close == "]" || close == "}" ->
      contains_named_table(rest, depth - 1)
    [_, ..rest] -> contains_named_table(rest, depth)
  }
}
