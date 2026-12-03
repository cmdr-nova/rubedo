//// The Erlang half of the process-wide registration check. glinter reads only
//// Gleam, so this scans the `.erl` and `.hrl` files in each workspace
//// package's `src/` (`apps/albedo`, the SDK, and extensions included)
//// for calls to the facilities in `albedo_lint/registrations`.
//// It tokenizes sources with OTP's `erl_scan`. Comments, strings, and
//// character literals scan as non-atom tokens so they cannot match, and quoted
//// atoms read as their atom names. Unqualified calls to functions listed in
//// `-import(Module, [Function/Arity, ...]).` declarations resolve to
//// `Module:Function`. `ets:new` counts only when `named_table`
//// appears in its argument list, and an OTP start only when its first argument
//// is a `{local, _}`, `{global, _}`, or `{via, _, _}` name. `apply/3`,
//// `erlang:apply/3`, and a `{M, F, [Args]}` tuple such as a child spec's start
//// count as the call they name when the module and function are literal atoms.
////
//// `albedo-lint --erlang-registrations --project DIR` runs it. It also fails
//// on `.erl` and `.hrl` allow-list entries that match nothing, so a removed
//// use takes its exemption with it.

import albedo_lint/index
import albedo_lint/registrations.{type Allowed}
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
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
    list.flat_map(package_sources, fn(directory) {
      case simplifile.get_files(prefix <> directory) {
        Ok(files) -> files
        Error(_) -> []
      }
    })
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

type Charlist

@external(erlang, "unicode", "characters_to_list")
fn to_charlist(text: String) -> Charlist

@external(erlang, "erl_scan", "string")
fn erl_scan_string(source: Charlist, start_line: Int) -> Dynamic

@external(erlang, "erlang", "is_atom")
fn is_atom(data: Dynamic) -> Bool

@external(erlang, "erlang", "atom_to_binary")
fn atom_to_binary(atom: Dynamic) -> String

type Token {
  Atom(name: String, line: Int)
  Mark(text: String, line: Int)
  Dot(line: Int)
  Integer(value: Int, line: Int)
  Other(line: Int)
}

/// Each registration call in an Erlang source, as `module:function` and the
/// line it starts on.
pub fn calls(source: String) -> List(#(String, Int)) {
  case decode.run(erl_scan_string(to_charlist(source), 1), scanned_decoder()) {
    Ok(tokens) -> scan(tokens, collect_imports(tokens, True, dict.new()), [])
    Error(_) -> []
  }
}

fn scanned_decoder() -> decode.Decoder(List(Token)) {
  use tag <- decode.subfield([0], atom_name_decoder())
  case tag {
    "ok" -> decode.at([1], decode.list(token_decoder()))
    _ -> decode.failure([], expected: "ok")
  }
}

fn token_decoder() -> decode.Decoder(Token) {
  use tag <- decode.subfield([0], atom_name_decoder())
  use line <- decode.subfield([1], decode.int)
  case tag {
    "atom" -> {
      use name <- decode.subfield([2], atom_name_decoder())
      decode.success(Atom(name, line))
    }
    "(" | ")" | "[" | "]" | "{" | "}" | "<<" | ">>" | ":" | "," | "-" | "/" ->
      decode.success(Mark(tag, line))
    // Reserved words that open or close an expression block, so an argument
    // count skips the commas inside them.
    "fun" | "begin" | "case" | "if" | "receive" | "try" | "maybe" | "end" ->
      decode.success(Mark(tag, line))
    "dot" -> decode.success(Dot(line))
    "integer" -> {
      use value <- decode.subfield([2], decode.int)
      decode.success(Integer(value, line))
    }
    _ -> decode.success(Other(line))
  }
}

fn atom_name_decoder() -> decode.Decoder(String) {
  decode.new_primitive_decoder("Atom", fn(data) {
    case is_atom(data) {
      True -> Ok(atom_to_binary(data))
      False -> Error("")
    }
  })
}

fn collect_imports(
  tokens: List(Token),
  at_form_start: Bool,
  imports: Dict(#(String, Int), String),
) -> Dict(#(String, Int), String) {
  case tokens {
    [] -> imports
    [
      Mark("-", _),
      Atom("import", _),
      Mark("(", _),
      Atom(module, _),
      Mark(",", _),
      Mark("[", _),
      ..rest
    ]
      if at_form_start
    -> {
      let #(imports, remaining) = parse_import_list(rest, module, imports)
      case remaining {
        [Dot(_), ..after_dot] -> collect_imports(after_dot, True, imports)
        _ -> collect_imports(remaining, False, imports)
      }
    }
    [Dot(_), ..rest] -> collect_imports(rest, True, imports)
    [_, ..rest] -> collect_imports(rest, False, imports)
  }
}

fn parse_import_list(
  tokens: List(Token),
  module: String,
  imports: Dict(#(String, Int), String),
) -> #(Dict(#(String, Int), String), List(Token)) {
  case tokens {
    [Mark("]", _), Mark(")", _), ..rest] -> #(imports, rest)
    [Atom(function, _), Mark("/", _), Integer(arity, _), Mark(",", _), ..rest] ->
      parse_import_list(
        rest,
        module,
        dict.insert(imports, #(function, arity), module),
      )
    [
      Atom(function, _),
      Mark("/", _),
      Integer(arity, _),
      Mark("]", _),
      Mark(")", _),
      ..rest
    ] -> #(dict.insert(imports, #(function, arity), module), rest)
    _ -> #(imports, tokens)
  }
}

fn scan(
  remaining: List(Token),
  imports: Dict(#(String, Int), String),
  found: List(#(String, Int)),
) -> List(#(String, Int)) {
  case remaining {
    [] -> list.reverse(found)
    [
      Mark("-", _),
      Atom("import", _),
      Mark("(", _),
      Atom(module, _),
      Mark(",", _),
      Mark("[", _),
      ..rest
    ] -> {
      let #(_, remaining) = parse_import_list(rest, module, dict.new())
      scan(remaining, imports, found)
    }
    // apply/3 with literal atoms makes the call it names. Its arguments
    // follow as a list.
    [
      Atom("erlang", line),
      Mark(":", _),
      Atom("apply", _),
      Mark("(", _),
      Atom(module, _),
      Mark(",", _),
      Atom(function, _),
      Mark(",", _),
      ..rest
    ]
    | [
        Atom("apply", line),
        Mark("(", _),
        Atom(module, _),
        Mark(",", _),
        Atom(function, _),
        Mark(",", _),
        ..rest
      ] ->
      scan(
        rest,
        imports,
        list.append(call(module, function, line, rest), found),
      )
    // A `{Module, Function, Arguments}` tuple, such as a child spec's start,
    // makes the call it names.
    [
      Mark("{", _),
      Atom(module, line),
      Mark(",", _),
      Atom(function, _),
      Mark(",", _),
      Mark("[", _) as open,
      ..rest
    ] ->
      scan(
        rest,
        imports,
        list.append(call(module, function, line, [open, ..rest]), found),
      )
    [Atom(module, line), Mark(":", _), Atom(function, _), ..rest] ->
      scan(
        rest,
        imports,
        list.append(call(module, function, line, rest), found),
      )
    // A remote call whose module is not a literal atom, such as
    // `?MODULE:register(x)` or `Mod:register(x)`, does not call the bare BIF.
    [Mark(":", _), Atom(_, _), ..rest] -> scan(rest, imports, found)
    // A bare call resolves to an explicit import of that name and arity
    // first, and only then to an auto-imported BIF.
    [Atom(function, line), Mark("(", _) as open, ..rest] -> {
      let arity = arity(rest, 0, 0, False)
      case dict.get(imports, #(function, arity)), function, arity {
        Ok(module), _, _ ->
          scan(
            rest,
            imports,
            list.append(call(module, function, line, [open, ..rest]), found),
          )
        Error(Nil), "registered", 0
        | Error(Nil), "register", 2
        | Error(Nil), "unregister", 1
        | Error(Nil), "whereis", 1
        -> scan(rest, imports, [#("erlang:" <> function, line), ..found])
        Error(Nil), _, _ -> scan(rest, imports, found)
      }
    }
    [_, ..rest] -> scan(rest, imports, found)
  }
}

/// How many arguments a call passes, given the tokens after its opening
/// parenthesis: the top-level commas before the closing one, plus one when
/// anything precedes it.
fn arity(tokens: List(Token), depth: Int, commas: Int, any: Bool) -> Int {
  case tokens {
    [] | [Dot(_), ..] ->
      case any {
        True -> commas + 1
        False -> 0
      }
    [Mark(")", _), ..] if depth == 0 ->
      case any {
        True -> commas + 1
        False -> 0
      }
    [Mark(",", _), ..rest] if depth == 0 -> arity(rest, depth, commas + 1, True)
    // An anonymous `fun (...) -> ... end` opens a block closed by `end`; a
    // `fun name/1` reference opens nothing.
    [Mark("fun", _), Mark("(", _) as open, ..rest] ->
      arity([open, ..rest], depth + 1, commas, True)
    [Mark("(", _), ..rest]
    | [Mark("[", _), ..rest]
    | [Mark("{", _), ..rest]
    | [Mark("<<", _), ..rest]
    | [Mark("begin", _), ..rest]
    | [Mark("case", _), ..rest]
    | [Mark("if", _), ..rest]
    | [Mark("receive", _), ..rest]
    | [Mark("try", _), ..rest]
    | [Mark("maybe", _), ..rest] -> arity(rest, depth + 1, commas, True)
    [Mark(")", _), ..rest]
    | [Mark("]", _), ..rest]
    | [Mark("}", _), ..rest]
    | [Mark(">>", _), ..rest]
    | [Mark("end", _), ..rest] -> arity(rest, depth - 1, commas, True)
    [_, ..rest] -> arity(rest, depth, commas, True)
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

/// Whether the argument list that starts these tokens begins with a
/// `{local, _}`, `{global, _}`, or `{via, _, _}` process name.
fn names_process(arguments: List(Token)) -> Bool {
  case arguments {
    [Mark(open, _), Mark("{", _), Atom(scope, _), Mark(",", _), ..] ->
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
    [Atom("named_table", _), ..] -> True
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
