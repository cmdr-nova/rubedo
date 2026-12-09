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
//// A declaration inside an `-ifdef`, `-ifndef`, or `-if` branch hides a BIF
//// only from calls in that same branch or nested inside it, since another
//// build may compile the call without the declaration.
//// `ets:new` counts only when `named_table` appears in its argument list, and
//// an OTP start only when its first argument is a `{local, _}`, `{global, _}`,
//// or `{via, _, _}` name. `apply/3`,
//// `erlang:apply/3`, and a `{M, F, [Args]}` tuple such as a child spec's start
//// count as the call they name when the module and function are literal atoms.
////
//// `albedo-lint --erlang-registrations --project DIR` runs it. It also fails
//// on `.erl` and `.hrl` allow-list entries that match nothing, so a removed
//// use takes its exemption with it, and flags `-include(...)` directives and
//// `-include_lib("*_records.hrl")` across every workspace package's `src/`
//// and `test/` so Erlang modules cannot include generated Gleam record
//// headers (robot-docs/contributing.md). OTP `-include_lib(...)` headers
//// remain allowed.

import albedo_lint/index
import albedo_lint/registrations.{type Allowed}
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import simplifile

/// A call outside the allow-list, a disallowed `-include` directive, an
/// unreadable directory/file, a tokenization failure, or an allow-list entry
/// that matches nothing.
pub type Finding {
  Unreviewed(path: String, line: Int, target: String)
  IncludedHeader(path: String, line: Int, header: String)
  Stale(entry: Allowed)
  UnreadableFile(path: String, reason: simplifile.FileError)
  ScanError(path: String)
}

/// Check every Erlang file in scope under the project root.
pub fn check(root: String, entries: List(Allowed)) -> List(Finding) {
  let prefix = case string.ends_with(root, "/") {
    True -> root
    False -> root <> "/"
  }
  let packages = index.workspace_packages(prefix)
  let #(src_files, src_read_errors) =
    erlang_files(prefix, list.map(packages, fn(package) { package <> "/src" }))
  let #(test_files, test_read_errors) =
    erlang_files(prefix, list.map(packages, fn(package) { package <> "/test" }))
  let read_errors = list.append(src_read_errors, test_read_errors)
  let scanned_src = list.map(src_files, scan_file)
  let scanned = list.append(scanned_src, list.map(test_files, scan_file))
  let scan_errors =
    scanned
    |> list.filter_map(fn(item) {
      case item {
        #(path, Error(Nil)) -> Ok(ScanError(path:))
        _ -> Error(Nil)
      }
    })
  let failed_paths =
    list.filter_map(list.append(read_errors, scan_errors), failed_path)
  let found = registration_calls(scanned_src)
  let unreviewed =
    list.filter_map(found, fn(call) {
      let #(path, target, line) = call
      case registrations.allowed(entries, path, target) {
        True -> Error(Nil)
        False -> Ok(Unreviewed(path:, line:, target:))
      }
    })
  let included_headers = header_findings(scanned)
  let stale = stale_entries(entries, failed_paths, found)
  list.flatten([read_errors, scan_errors, unreviewed, included_headers, stale])
}

type ScannedFile =
  #(String, Result(List(Token), Nil))

fn scan_file(file: #(String, String)) -> ScannedFile {
  let #(path, source) = file
  #(path, tokenize(source))
}

fn failed_path(finding: Finding) -> Result(String, Nil) {
  case finding {
    UnreadableFile(path:, ..) | ScanError(path:) -> Ok(path)
    _ -> Error(Nil)
  }
}

fn registration_calls(
  scanned_src: List(ScannedFile),
) -> List(#(String, String, Int)) {
  list.flat_map(scanned_src, fn(item) {
    case item {
      #(path, Ok(tokens)) ->
        calls_from_tokens(tokens)
        |> list.map(fn(call) { #(path, call.0, call.1) })
      #(_, Error(Nil)) -> []
    }
  })
}

fn header_findings(scanned: List(ScannedFile)) -> List(Finding) {
  scanned
  |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
  |> list.flat_map(fn(item) {
    case item {
      #(path, Ok(tokens)) ->
        scan_includes(tokens, True, [])
        |> list.map(fn(entry) {
          IncludedHeader(path:, line: entry.1, header: entry.0)
        })
      #(_, Error(Nil)) -> []
    }
  })
}

fn stale_entries(
  entries: List(Allowed),
  failed_paths: List(String),
  found: List(#(String, String, Int)),
) -> List(Finding) {
  entries
  |> list.filter(fn(entry) {
    erlang_file(entry.path) && !list.contains(failed_paths, entry.path)
  })
  |> list.filter(fn(entry) {
    !list.any(found, fn(call) { call.0 == entry.path && call.1 == entry.target })
  })
  |> list.map(Stale)
}

fn erlang_files(
  prefix: String,
  directories: List(String),
) -> #(List(#(String, String)), List(Finding)) {
  let #(listed, dir_errors) =
    list.fold(directories, #([], []), fn(acc, directory) {
      let #(files_acc, errors_acc) = acc
      case simplifile.get_files(prefix <> directory) {
        Ok(files) -> #(list.append(files_acc, files), errors_acc)
        Error(simplifile.Enoent) -> acc
        Error(reason) -> #(files_acc, [
          UnreadableFile(path: directory, reason:),
          ..errors_acc
        ])
      }
    })
  let #(sources_rev, file_errors_rev) =
    listed
    |> list.filter(erlang_file)
    |> list.sort(string.compare)
    |> list.fold(#([], []), fn(acc, file) {
      let #(sources, errors) = acc
      let path = string.drop_start(file, string.length(prefix))
      case simplifile.read(file) {
        Ok(source) -> #([#(path, source), ..sources], errors)
        Error(reason) -> #(sources, [UnreadableFile(path:, reason:), ..errors])
      }
    })
  #(
    list.reverse(sources_rev),
    list.append(list.reverse(dir_errors), list.reverse(file_errors_rev)),
  )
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
    IncludedHeader(path:, line:, header:) ->
      path
      <> ":"
      <> int.to_string(line)
      <> ": -include(\""
      <> header
      <> "\") is disallowed in Erlang sources. Do not -include generated Gleam record headers or local headers in Erlang; write the typed logic in Gleam instead (OTP -include_lib headers are allowed)."
    Stale(entry:) ->
      entry.path
      <> ": the allow-list entry for "
      <> entry.target
      <> " matches no call. Delete it from tools/lint/src/albedo_lint/registrations.gleam."
    UnreadableFile(path:, reason:) ->
      path
      <> ": could not read Erlang source ("
      <> simplifile.describe_error(reason)
      <> ")."
    ScanError(path:) -> path <> ": could not tokenize Erlang source."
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

@external(erlang, "erlang", "is_list")
fn is_list(data: Dynamic) -> Bool

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(chars: Dynamic) -> Dynamic

type Token {
  Atom(name: String, line: Int)
  Mark(text: String, line: Int)
  Dot(line: Int)
  Integer(value: Int, line: Int)
  StringLiteral(value: String, line: Int)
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
    /// The conditional branches holding an `-import` of each name and arity.
    import_branches: Dict(#(String, Int), List(Branch)),
    /// The branches holding a `-compile({no_auto_import, [...]})` of each
    /// name and arity.
    no_auto_import: Dict(#(String, Int), List(Branch)),
    /// The branches defining each of the module's own functions.
    locals: Dict(#(String, Int), List(Branch)),
  )
}

fn tokenize(source: String) -> Result(List(Token), Nil) {
  decode.run(erl_scan_string(to_charlist(source), 1), scanned_decoder())
  |> result.replace_error(Nil)
}

/// Each registration call in an Erlang source, as `module:function` and the
/// line it starts on.
pub fn calls(source: String) -> List(#(String, Int)) {
  case tokenize(source) {
    Ok(tokens) -> calls_from_tokens(tokens)
    Error(Nil) -> []
  }
}

fn calls_from_tokens(tokens: List(Token)) -> List(#(String, Int)) {
  let branches = branch_starts(tokens, True, 0, [], [#(0, [])])
  let #(tokens, locals) = drop_heads(tokens, True, branches, [], dict.new())
  let declarations =
    collect_declarations(
      tokens,
      True,
      branches,
      Declarations(
        imports: dict.new(),
        import_branches: dict.new(),
        no_auto_import: dict.new(),
        locals:,
      ),
    )
  scan(tokens, branches, declarations, [])
}

/// Each disallowed `-include(...)` or `-include_lib("*_records.hrl")`
/// directive in an Erlang source, as header path and line number.
pub fn includes(source: String) -> List(#(String, Int)) {
  case tokenize(source) {
    Ok(tokens) -> scan_includes(tokens, True, [])
    Error(Nil) -> []
  }
}

fn scan_includes(
  tokens: List(Token),
  at_form_start: Bool,
  found: List(#(String, Int)),
) -> List(#(String, Int)) {
  case tokens, at_form_start {
    [], _ -> list.reverse(found)
    [
      Mark("-", line),
      Atom("include", _),
      Mark("(", _),
      StringLiteral(first, _),
      ..rest
    ],
      True
    -> {
      let #(header, remaining) = collect_adjacent_strings(rest, first)
      scan_includes(remaining, False, [#(header, line), ..found])
    }
    [Mark("-", line), Atom("include", _), Mark("(", _), ..rest], True ->
      scan_includes(rest, False, [#("<non-literal>", line), ..found])
    [
      Mark("-", line),
      Atom("include_lib", _),
      Mark("(", _),
      StringLiteral(first, _),
      ..rest
    ],
      True
    -> {
      let #(header, remaining) = collect_adjacent_strings(rest, first)
      case string.ends_with(header, "_records.hrl") {
        True -> scan_includes(remaining, False, [#(header, line), ..found])
        False -> scan_includes(remaining, False, found)
      }
    }
    [Dot(_), ..rest], _ -> scan_includes(rest, True, found)
    [_, ..rest], _ -> scan_includes(rest, False, found)
  }
}

fn collect_adjacent_strings(
  tokens: List(Token),
  acc: String,
) -> #(String, List(Token)) {
  case tokens {
    [StringLiteral(part, _), ..rest] ->
      collect_adjacent_strings(rest, acc <> part)
    _ -> #(acc, tokens)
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
    // `else` is reserved where the `maybe` feature is enabled, and also
    // names the `-else` directive.
    "else" -> decode.success(Mark(tag, line))
    "dot" -> decode.success(Dot(line))
    "var" -> decode.success(Variable(line))
    "integer" -> {
      use value <- decode.subfield([2], decode.int)
      decode.success(Integer(value, line))
    }
    "string" -> {
      use value <- decode.subfield([2], charlist_decoder())
      decode.success(StringLiteral(value, line))
    }
    _ -> decode.success(Other(line))
  }
}

fn charlist_decoder() -> decode.Decoder(String) {
  decode.new_primitive_decoder("Charlist", fn(data) {
    case is_list(data) {
      True ->
        decode.run(characters_to_binary(data), decode.string)
        |> result.replace_error("")
      False -> Error("")
    }
  })
}

fn atom_name_decoder() -> decode.Decoder(String) {
  decode.new_primitive_decoder("Atom", fn(data) {
    case is_atom(data) {
      True -> Ok(atom_to_binary(data))
      False -> Error("")
    }
  })
}

/// The conditional-compilation branches enclosing a line, innermost first.
/// Each `-ifdef`, `-ifndef`, `-if`, `-elif`, and `-else` opens a branch with
/// its own number.
type Branch =
  List(Int)

/// Where each branch starts: the line of the directive that opens or leaves
/// it, latest first, with the branch that holds the lines after it.
fn branch_starts(
  tokens: List(Token),
  at_form_start: Bool,
  opened: Int,
  open: Branch,
  starts: List(#(Int, Branch)),
) -> List(#(Int, Branch)) {
  case tokens, at_form_start {
    [], _ -> starts
    [Mark("-", line), Atom("ifdef", _), ..rest], True
    | [Mark("-", line), Atom("ifndef", _), ..rest], True
    | [Mark("-", line), Mark("if", _), ..rest], True
    -> {
      let open = [opened + 1, ..open]
      branch_starts(rest, False, opened + 1, open, [#(line, open), ..starts])
    }
    [Mark("-", line), Atom("elif", _), ..rest], True
    | [Mark("-", line), Atom("else", _), ..rest], True
    | [Mark("-", line), Mark("else", _), ..rest], True
    -> {
      let open = [opened + 1, ..list.drop(open, 1)]
      branch_starts(rest, False, opened + 1, open, [#(line, open), ..starts])
    }
    [Mark("-", line), Atom("endif", _), ..rest], True -> {
      let open = list.drop(open, 1)
      branch_starts(rest, False, opened, open, [#(line, open), ..starts])
    }
    [Dot(_), ..rest], _ -> branch_starts(rest, True, opened, open, starts)
    [_, ..rest], _ -> branch_starts(rest, False, opened, open, starts)
  }
}

/// The branch holding `line`.
fn branch_at(starts: List(#(Int, Branch)), line: Int) -> Branch {
  case list.find(starts, fn(start) { start.0 <= line }) {
    Ok(#(_, branch)) -> branch
    Error(Nil) -> []
  }
}

/// Whether a declaration in branch `declared` is compiled into every build
/// that compiles a call in branch `called`: the call's branch is the
/// declaration's or nested inside it.
fn covers(declared: Branch, called: Branch) -> Bool {
  let extra = list.length(called) - list.length(declared)
  extra >= 0 && list.drop(called, extra) == declared
}

/// Record that `key` is declared in `branch`.
fn declared(
  declarations: Dict(#(String, Int), List(Branch)),
  key: #(String, Int),
  branch: Branch,
) -> Dict(#(String, Int), List(Branch)) {
  dict.upsert(declarations, key, fn(branches) {
    case branches {
      Some(branches) -> [branch, ..branches]
      None -> [branch]
    }
  })
}

/// Whether `key` is declared in a branch that covers a call in `called`.
fn declared_for(
  declarations: Dict(#(String, Int), List(Branch)),
  key: #(String, Int),
  called: Branch,
) -> Bool {
  case dict.get(declarations, key) {
    Ok(branches) -> list.any(branches, covers(_, called))
    Error(Nil) -> False
  }
}

/// Replace the name in each function clause's head, a `name(` at the start
/// of a form or after the `;` that ends the previous clause, so it does not
/// read as a call, and collect the names and arities it defines.
fn drop_heads(
  tokens: List(Token),
  at_clause_start: Bool,
  branches: List(#(Int, Branch)),
  kept: List(Token),
  locals: Dict(#(String, Int), List(Branch)),
) -> #(List(Token), Dict(#(String, Int), List(Branch))) {
  case tokens {
    [] -> #(list.reverse(kept), locals)
    [Atom(name, line), Mark("(", _) as open, ..rest] if at_clause_start -> {
      let locals = case arity(rest, 0, 0, False) {
        Some(arity) ->
          declared(locals, #(name, arity), branch_at(branches, line))
        None -> locals
      }
      drop_heads(rest, False, branches, [open, Other(line), ..kept], locals)
    }
    [Dot(_) as token, ..rest] | [Mark(";", _) as token, ..rest] ->
      drop_heads(rest, True, branches, [token, ..kept], locals)
    [token, ..rest] ->
      drop_heads(rest, False, branches, [token, ..kept], locals)
  }
}

fn add_imported_module(
  imports: Dict(#(String, Int), List(String)),
  function: #(String, Int),
  module: String,
) -> Dict(#(String, Int), List(String)) {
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
}

fn collect_declarations(
  tokens: List(Token),
  at_form_start: Bool,
  branches: List(#(Int, Branch)),
  declarations: Declarations,
) -> Declarations {
  case tokens {
    [] -> declarations
    [
      Mark("-", line),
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
          add_imported_module(imports, function, module)
        })
      let branch = branch_at(branches, line)
      let import_branches =
        list.fold(functions, declarations.import_branches, fn(found, function) {
          declared(found, function, branch)
        })
      collect_declarations(
        remaining,
        False,
        branches,
        Declarations(..declarations, imports:, import_branches:),
      )
    }
    [Mark("-", _), Atom("compile", _), ..rest] if at_form_start ->
      compile_options(rest, branches, declarations)
    [Dot(_), ..rest] -> collect_declarations(rest, True, branches, declarations)
    [_, ..rest] -> collect_declarations(rest, False, branches, declarations)
  }
}

/// Read every `{no_auto_import, [Function/Arity, ...]}` in a `-compile` form,
/// then go on with the next form.
fn compile_options(
  tokens: List(Token),
  branches: List(#(Int, Branch)),
  declarations: Declarations,
) -> Declarations {
  case tokens {
    [] -> declarations
    [Dot(_), ..rest] -> collect_declarations(rest, True, branches, declarations)
    [
      Mark("{", _),
      Atom("no_auto_import", line),
      Mark(",", _),
      Mark("[", _),
      ..rest
    ] -> {
      let #(functions, remaining) = function_list(rest, [])
      let branch = branch_at(branches, line)
      let no_auto_import =
        list.fold(functions, declarations.no_auto_import, fn(found, function) {
          declared(found, function, branch)
        })
      compile_options(
        remaining,
        branches,
        Declarations(..declarations, no_auto_import:),
      )
    }
    [_, ..rest] -> compile_options(rest, branches, declarations)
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
/// registration BIF of that name: the call may have the BIF's arity, and
/// in some build that compiles the call in `branch`, no `-import` takes that
/// name and arity and no local function shadows it.
fn reaches_bif(
  declarations: Declarations,
  function: String,
  arity: Option(Int),
  branch: Branch,
) -> Bool {
  case bif_arity(function) {
    Ok(bif) -> {
      let key = #(function, bif)
      let shadowed =
        declared_for(declarations.no_auto_import, key, branch)
        && declared_for(declarations.locals, key, branch)
      { arity == Some(bif) || arity == None }
      && !declared_for(declarations.import_branches, key, branch)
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
  branches: List(#(Int, Branch)),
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
      scan(remaining, branches, declarations, found)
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
        branches,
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
        branches,
        declarations,
        list.append(call(module, function, line, [open, ..rest]), found),
      )
    [Atom(module, line), Mark(":", _), Atom(function, _), ..rest] ->
      scan(
        rest,
        branches,
        declarations,
        list.append(call(module, function, line, rest), found),
      )
    // A remote call whose module is not a literal atom, such as
    // `?MODULE:register(x)` or `Mod:register(x)`, does not call the bare BIF.
    [Mark(":", _), Atom(_, _), ..rest] ->
      scan(rest, branches, declarations, found)
    // A bare call resolves to an explicit import of that name and arity
    // first, and only then to an auto-imported BIF. A call of unknown arity
    // counts every import of its name.
    [Atom(function, line), Mark("(", _) as open, ..rest] -> {
      let arity = arity(rest, 0, 0, False)
      let via_imports =
        imported(declarations, function, arity)
        |> list.flat_map(call(_, function, line, [open, ..rest]))
      let via_bif = case
        reaches_bif(declarations, function, arity, branch_at(branches, line))
      {
        True -> [#("erlang:" <> function, line)]
        False -> []
      }
      scan(
        rest,
        branches,
        declarations,
        list.append(list.reverse(list.append(via_imports, via_bif)), found),
      )
    }
    [_, ..rest] -> scan(rest, branches, declarations, found)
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
  case tokens, depth {
    [], _ | [Dot(_), ..], _ -> finish_arity(any, commas)
    [Mark(")", _), ..], 0 -> finish_arity(any, commas)
    [Mark("?", _), ..], _ -> None
    [Mark(",", _), ..rest], 0 -> arity(rest, 0, commas + 1, True)
    // An anonymous `fun (...) -> ... end` or named `fun Name(...) -> ... end`
    // opens a block closed by `end`; a `fun name/1` or `fun m:f/1` reference
    // opens nothing.
    [Mark("fun", _), Mark("(", _) as open, ..rest], _
    | [Mark("fun", _), Variable(_), Mark("(", _) as open, ..rest], _
    -> arity([open, ..rest], depth + 1, commas, True)
    [Mark("(", _), ..rest], _
    | [Mark("[", _), ..rest], _
    | [Mark("{", _), ..rest], _
    | [Mark("<<", _), ..rest], _
    | [Mark("begin", _), ..rest], _
    | [Mark("case", _), ..rest], _
    | [Mark("if", _), ..rest], _
    | [Mark("receive", _), ..rest], _
    | [Mark("try", _), ..rest], _
    | [Mark("maybe", _), ..rest], _
    -> arity(rest, depth + 1, commas, True)
    [Mark(")", _), ..rest], _
    | [Mark("]", _), ..rest], _
    | [Mark("}", _), ..rest], _
    | [Mark(">>", _), ..rest], _
    | [Mark("end", _), ..rest], _
    -> arity(rest, depth - 1, commas, True)
    [_, ..rest], _ -> arity(rest, depth, commas, True)
  }
}

fn finish_arity(any: Bool, commas: Int) -> Option(Int) {
  use <- bool.guard(!any, Some(0))
  Some(commas + 1)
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
  case remaining, depth {
    [], _ -> False
    [Atom("named_table", _), ..], _ -> True
    [Mark("(", _), ..rest], _
    | [Mark("[", _), ..rest], _
    | [Mark("{", _), ..rest], _
    -> contains_named_table(rest, depth + 1)
    [Mark(")", _), ..], 1 | [Mark("]", _), ..], 1 | [Mark("}", _), ..], 1 ->
      False
    [Mark(")", _), ..rest], _
    | [Mark("]", _), ..rest], _
    | [Mark("}", _), ..rest], _
    -> contains_named_table(rest, depth - 1)
    [_, ..rest], _ -> contains_named_table(rest, depth)
  }
}
