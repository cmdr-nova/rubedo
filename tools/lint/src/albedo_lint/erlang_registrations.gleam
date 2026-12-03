//// The Erlang half of the process-wide registration check. glinter reads only
//// Gleam, so this scans the `.erl` and `.hrl` files in each workspace
//// package's `src/` (`apps/albedo`, the SDK, and extensions included)
//// for calls to the facilities in `albedo_lint/registrations`.
//// It tokenizes sources with OTP's `erl_scan`. Comments, strings, and
//// character literals scan as non-atom tokens so they cannot match, and quoted
//// atoms read as their atom names. Unqualified calls to functions listed in
//// `-import(Module, [Function/Arity, ...]).` declarations resolve to
//// `Module:Function`. Without a preprocessor, the resolution is conservative:
//// a call whose arguments use a macro may have any arity, and every import of
//// a name and arity counts, including one in an inactive `-ifdef` branch. A
//// function clause's head is not a call, and a local function that
//// `-compile({no_auto_import, [...]})` lets shadow a BIF is not that BIF.
//// Only declarations outside every `-ifdef`, `-ifndef`, and `-if` block can
//// hide a BIF, since a conditional one may be absent from the build.
//// `ets:new` counts only when `named_table` appears in its argument list, and
//// an OTP start only when its first argument is a `{local, _}`, `{global, _}`,
//// or `{via, _, _}` name. `apply/3`,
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
import gleam/option.{type Option, None, Some}
import gleam/set.{type Set}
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
  Variable(line: Int)
  Other(line: Int)
}

/// What a module's attributes and function heads declare about the names an
/// unqualified call may resolve to.
type Declarations {
  Declarations(
    /// Every module imported under each name and arity, from every
    /// `-import`, whichever conditional branch holds it.
    imports: Dict(#(String, Int), List(String)),
    /// Names and arities imported outside any conditional block.
    unconditional_imports: Set(#(String, Int)),
    /// Names and arities listed in `-compile({no_auto_import, [...]})`
    /// outside any conditional block.
    no_auto_import: Set(#(String, Int)),
    /// Names and arities of the module's own functions defined outside any
    /// conditional block.
    locals: Set(#(String, Int)),
  )
}

/// Each registration call in an Erlang source, as `module:function` and the
/// line it starts on.
pub fn calls(source: String) -> List(#(String, Int)) {
  case decode.run(erl_scan_string(to_charlist(source), 1), scanned_decoder()) {
    Ok(tokens) -> {
      let depth = conditional_depth(tokens, 0)
      let #(tokens, locals) = drop_heads(tokens, True, depth, [], set.new())
      let declarations =
        collect_declarations(
          tokens,
          True,
          depth,
          Declarations(
            imports: dict.new(),
            unconditional_imports: set.new(),
            no_auto_import: set.new(),
            locals:,
          ),
        )
      scan(tokens, declarations, [])
    }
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
    "("
    | ")"
    | "["
    | "]"
    | "{"
    | "}"
    | "<<"
    | ">>"
    | ":"
    | ","
    | ";"
    | "-"
    | "/"
    | "?" -> decode.success(Mark(tag, line))
    // Reserved words that open or close an expression block, so an argument
    // count skips the commas inside them.
    "fun" | "begin" | "case" | "if" | "receive" | "try" | "maybe" | "end" ->
      decode.success(Mark(tag, line))
    "dot" -> decode.success(Dot(line))
    "var" -> decode.success(Variable(line))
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

/// The conditional-compilation nesting inside the form that `tokens` starts,
/// given the nesting `depth` before it. `-else` and `-elif` stay inside the
/// block.
fn conditional_depth(tokens: List(Token), depth: Int) -> Int {
  case tokens {
    [Mark("-", _), Atom("ifdef", _), ..]
    | [Mark("-", _), Atom("ifndef", _), ..]
    | [Mark("-", _), Mark("if", _), ..] -> depth + 1
    [Mark("-", _), Atom("endif", _), ..] -> int.max(depth - 1, 0)
    _ -> depth
  }
}

/// Replace the name in each function clause's head, a `name(` at the start
/// of a form or after the `;` that ends the previous clause, so it does not
/// read as a call, and collect the names and arities it defines.
fn drop_heads(
  tokens: List(Token),
  at_clause_start: Bool,
  depth: Int,
  kept: List(Token),
  locals: Set(#(String, Int)),
) -> #(List(Token), Set(#(String, Int))) {
  case tokens {
    [] -> #(list.reverse(kept), locals)
    [Atom(name, line), Mark("(", _) as open, ..rest] if at_clause_start -> {
      let locals = case depth, arity(rest, 0, 0, False) {
        0, Some(arity) -> set.insert(locals, #(name, arity))
        _, _ -> locals
      }
      drop_heads(rest, False, depth, [open, Other(line), ..kept], locals)
    }
    [Dot(_) as token, ..rest] ->
      drop_heads(
        rest,
        True,
        conditional_depth(rest, depth),
        [token, ..kept],
        locals,
      )
    [Mark(";", _) as token, ..rest] ->
      drop_heads(rest, True, depth, [token, ..kept], locals)
    [token, ..rest] -> drop_heads(rest, False, depth, [token, ..kept], locals)
  }
}

fn collect_declarations(
  tokens: List(Token),
  at_form_start: Bool,
  depth: Int,
  declarations: Declarations,
) -> Declarations {
  case tokens {
    [] -> declarations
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
      let #(functions, remaining) = function_list(rest, [])
      let imports =
        list.fold(functions, declarations.imports, fn(imports, function) {
          dict.upsert(imports, function, fn(modules) {
            case modules {
              Some(modules) ->
                case list.contains(modules, module) {
                  True -> modules
                  False -> list.append(modules, [module])
                }
              None -> [module]
            }
          })
        })
      let unconditional_imports = case depth {
        0 ->
          set.union(
            declarations.unconditional_imports,
            set.from_list(functions),
          )
        _ -> declarations.unconditional_imports
      }
      collect_declarations(
        remaining,
        False,
        depth,
        Declarations(..declarations, imports:, unconditional_imports:),
      )
    }
    [Mark("-", _), Atom("compile", _), ..rest] if at_form_start ->
      compile_options(rest, depth, declarations)
    [Dot(_), ..rest] ->
      collect_declarations(
        rest,
        True,
        conditional_depth(rest, depth),
        declarations,
      )
    [_, ..rest] -> collect_declarations(rest, False, depth, declarations)
  }
}

/// Read every `{no_auto_import, [Function/Arity, ...]}` in a `-compile` form,
/// then go on with the next form.
fn compile_options(
  tokens: List(Token),
  depth: Int,
  declarations: Declarations,
) -> Declarations {
  case tokens {
    [] -> declarations
    [Dot(_), ..rest] ->
      collect_declarations(
        rest,
        True,
        conditional_depth(rest, depth),
        declarations,
      )
    [
      Mark("{", _),
      Atom("no_auto_import", _),
      Mark(",", _),
      Mark("[", _),
      ..rest
    ] -> {
      let #(functions, remaining) = function_list(rest, [])
      let no_auto_import = case depth {
        0 -> set.union(declarations.no_auto_import, set.from_list(functions))
        _ -> declarations.no_auto_import
      }
      compile_options(
        remaining,
        depth,
        Declarations(..declarations, no_auto_import:),
      )
    }
    [_, ..rest] -> compile_options(rest, depth, declarations)
  }
}

/// The `Function/Arity` entries of a list whose `[` has been read, and the
/// tokens after its `]`. A malformed entry ends the list early.
fn function_list(
  tokens: List(Token),
  functions: List(#(String, Int)),
) -> #(List(#(String, Int)), List(Token)) {
  case tokens {
    [Atom(function, _), Mark("/", _), Integer(arity, _), Mark(",", _), ..rest] ->
      function_list(rest, [#(function, arity), ..functions])
    [Atom(function, _), Mark("/", _), Integer(arity, _), Mark("]", _), ..rest] -> #(
      list.reverse([#(function, arity), ..functions]),
      rest,
    )
    [Mark("]", _), ..rest] -> #(list.reverse(functions), rest)
    _ -> #(list.reverse(functions), tokens)
  }
}

/// The modules an unqualified call to `function` may reach through
/// `-import`. A call of unknown arity may reach an import of any arity.
fn imported(
  declarations: Declarations,
  function: String,
  arity: Option(Int),
) -> List(String) {
  case arity {
    Some(arity) ->
      case dict.get(declarations.imports, #(function, arity)) {
        Ok(modules) -> modules
        Error(Nil) -> []
      }
    None ->
      dict.fold(declarations.imports, [], fn(modules, key, imported) {
        case key.0 == function {
          True -> list.append(modules, imported)
          False -> modules
        }
      })
      |> list.unique
  }
}

/// Whether an unqualified call to `function` may reach the auto-imported
/// registration BIF of that name: the call may have the BIF's arity, no
/// unconditional `-import` takes that name and arity, and no unconditional
/// local function shadows it.
fn reaches_bif(
  declarations: Declarations,
  function: String,
  arity: Option(Int),
) -> Bool {
  case bif_arity(function) {
    Ok(bif) -> {
      let key = #(function, bif)
      let shadowed =
        set.contains(declarations.no_auto_import, key)
        && set.contains(declarations.locals, key)
      { arity == Some(bif) || arity == None }
      && !set.contains(declarations.unconditional_imports, key)
      && !shadowed
    }
    Error(Nil) -> False
  }
}

/// The arity of the auto-imported registration BIF named `function`.
fn bif_arity(function: String) -> Result(Int, Nil) {
  case function {
    "registered" -> Ok(0)
    "register" -> Ok(2)
    "unregister" | "whereis" -> Ok(1)
    _ -> Error(Nil)
  }
}

fn scan(
  remaining: List(Token),
  declarations: Declarations,
  found: List(#(String, Int)),
) -> List(#(String, Int)) {
  case remaining {
    [] -> list.reverse(found)
    [
      Mark("-", _),
      Atom("import", _),
      Mark("(", _),
      Atom(_, _),
      Mark(",", _),
      Mark("[", _),
      ..rest
    ] -> {
      let #(_, remaining) = function_list(rest, [])
      scan(remaining, declarations, found)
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
        declarations,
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
        declarations,
        list.append(call(module, function, line, [open, ..rest]), found),
      )
    [Atom(module, line), Mark(":", _), Atom(function, _), ..rest] ->
      scan(
        rest,
        declarations,
        list.append(call(module, function, line, rest), found),
      )
    // A remote call whose module is not a literal atom, such as
    // `?MODULE:register(x)` or `Mod:register(x)`, does not call the bare BIF.
    [Mark(":", _), Atom(_, _), ..rest] -> scan(rest, declarations, found)
    // A bare call resolves to an explicit import of that name and arity
    // first, and only then to an auto-imported BIF. A call of unknown arity
    // counts every import of its name.
    [Atom(function, line), Mark("(", _) as open, ..rest] -> {
      let arity = arity(rest, 0, 0, False)
      let via_imports =
        imported(declarations, function, arity)
        |> list.flat_map(call(_, function, line, [open, ..rest]))
      let via_bif = case reaches_bif(declarations, function, arity) {
        True -> [#("erlang:" <> function, line)]
        False -> []
      }
      scan(
        rest,
        declarations,
        list.append(list.reverse(list.append(via_imports, via_bif)), found),
      )
    }
    [_, ..rest] -> scan(rest, declarations, found)
  }
}

/// How many arguments a call passes, given the tokens after its opening
/// parenthesis: the top-level commas before the closing one, plus one when
/// anything precedes it. A macro may expand to any number of arguments, so a
/// call that uses one has no known arity.
fn arity(
  tokens: List(Token),
  depth: Int,
  commas: Int,
  any: Bool,
) -> Option(Int) {
  case tokens {
    [] | [Dot(_), ..] ->
      case any {
        True -> Some(commas + 1)
        False -> Some(0)
      }
    [Mark(")", _), ..] if depth == 0 ->
      case any {
        True -> Some(commas + 1)
        False -> Some(0)
      }
    [Mark("?", _), ..] -> None
    [Mark(",", _), ..rest] if depth == 0 -> arity(rest, depth, commas + 1, True)
    // An anonymous `fun (...) -> ... end` or named `fun Name(...) -> ... end`
    // opens a block closed by `end`; a `fun name/1` or `fun m:f/1` reference
    // opens nothing.
    [Mark("fun", _), Mark("(", _) as open, ..rest]
    | [Mark("fun", _), Variable(_), Mark("(", _) as open, ..rest] ->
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
