//// Cross-module export references collected from Gleam sources, Erlang
//// sources, and shipment `-eval` scripts for `albedo_unused_exports`.

import albedo_lint/expressions
import glance
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None, Some}
import gleam/set.{type Set}
import gleam/string

const atom_module = "gleam/erlang/atom"

/// Whether an exported declaration is a `pub fn` or a `pub const`.
pub type ExportKind {
  PubFunction
  PubConstant
}

/// A `pub fn` or `pub const` declaration in a Gleam module.
pub type Export {
  Export(kind: ExportKind, name: String, location: glance.Span)
}

/// Collect the public functions and constants declared by `module`.
pub fn module_exports(module: glance.Module) -> List(Export) {
  let functions =
    list.filter_map(module.functions, fn(definition) {
      let function = definition.definition
      use <- bool.guard(function.publicity != glance.Public, Error(Nil))
      Ok(Export(
        kind: PubFunction,
        name: function.name,
        location: function.location,
      ))
    })
  let constants =
    list.filter_map(module.constants, fn(definition) {
      let constant = definition.definition
      use <- bool.guard(constant.publicity != glance.Public, Error(Nil))
      Ok(Export(
        kind: PubConstant,
        name: constant.name,
        location: constant.location,
      ))
    })
  list.append(functions, constants)
}

/// Parse a batch of Gleam sources once, returning their combined cross-module
/// export references and each source's own public declarations in input order.
pub fn analyze_gleam_sources(
  sources: List(String),
) -> #(Set(#(String, String)), List(List(Export))) {
  let #(refs, reversed_exports) =
    list.fold(sources, #(set.new(), []), fn(state, source) {
      let #(acc_refs, acc_exports) = state
      case glance.module(source) {
        Ok(module) -> #(collect_gleam_module(module, acc_refs), [
          module_exports(module),
          ..acc_exports
        ])
        Error(_) -> #(acc_refs, [[], ..acc_exports])
      }
    })
  #(refs, list.reverse(reversed_exports))
}

/// Add every cross-module `#(module_path, name)` reference found in `module`
/// into `acc`:
/// - unqualified value imports (`import foo/bar.{baz, qux as q}`)
/// - qualified member accesses (`alias.member`) in every expression position
/// - MFA trace tuples (`#(atom.create("a@b"), atom.create("fn"), arity)`),
///   including unqualified and aliased `atom.create` imports
/// - `@external(erlang, "a@b@c", "fn_name")` bindings on functions
pub fn collect_gleam_module(
  module: glance.Module,
  acc: Set(#(String, String)),
) -> Set(#(String, String)) {
  let #(qualifiers, atom_qualifiers, unqualified_atom_creates, acc) =
    collect_imports(module.imports, acc)
  let acc =
    collect_expressions(
      module,
      qualifiers,
      atom_qualifiers,
      unqualified_atom_creates,
      acc,
    )
  collect_externals(module.functions, acc)
}

/// Add every remote Erlang call `mod:func`, `-import(mod, [func/arity, ...])`,
/// literal `apply(mod, func, _)` / `erlang:apply(mod, func, _)`,
/// `rpc:call/cast/async_call(_, mod, func, _)`, and `{mod, func, _}` MFA tuple
/// found in an Erlang `.erl` or `.hrl` source file into `acc`, converting
/// Gleam's `@` module separators back to `/`.
pub fn collect_erlang_source(
  source: String,
  acc: Set(#(String, String)),
) -> Set(#(String, String)) {
  case decode.run(erl_scan_string(to_charlist(source), 1), scanned_decoder()) {
    Ok(tokens) -> scan_erlang_tokens(tokens, acc)
    Error(_) -> acc
  }
}

/// Scan a non-Erlang build/shipment script (such as `apps/albedo/shipment.nix`)
/// for Erlang `-eval` calls of the form `a@b@c:fn(`, `'a@b@c':fn(`,
/// `a@b : fn(`, or `foo:start(`.
pub fn collect_erl_eval_refs(
  source: String,
  acc: Set(#(String, String)),
) -> Set(#(String, String)) {
  collect_colon_pairs(string.split(source, ":"), acc)
}

fn collect_colon_pairs(
  parts: List(String),
  acc: Set(#(String, String)),
) -> Set(#(String, String)) {
  case parts {
    [left, right, ..rest] -> {
      let next_acc = case
        trailing_erlang_module(left),
        leading_erlang_fn(right)
      {
        Ok(erlang_module), Ok(function) ->
          insert_erlang_ref(acc, erlang_module, function)
        _, _ -> acc
      }
      collect_colon_pairs([right, ..rest], next_acc)
    }
    _ -> acc
  }
}

fn trailing_erlang_module(left: String) -> Result(String, Nil) {
  let trimmed = string.trim_end(left)
  let trimmed = case string.ends_with(trimmed, "'") {
    True -> string.drop_end(trimmed, 1)
    False -> trimmed
  }
  let module =
    string.to_graphemes(trimmed)
    |> list.reverse
    |> list.take_while(is_erlang_module_char)
    |> list.reverse
    |> string.concat
  case starts_lowercase(module) {
    True -> Ok(module)
    False -> Error(Nil)
  }
}

fn leading_erlang_fn(right: String) -> Result(String, Nil) {
  let trimmed = string.trim_start(right)
  let trimmed = case string.starts_with(trimmed, "'") {
    True -> string.drop_start(trimmed, 1)
    False -> trimmed
  }
  let graphemes = string.to_graphemes(trimmed)
  let name_chars = list.take_while(graphemes, is_identifier_char)
  let after = list.drop(graphemes, list.length(name_chars))
  let after = case after {
    ["'", ..rest] -> rest
    _ -> after
  }
  let after = list.drop_while(after, is_space)
  let name = string.concat(name_chars)
  case starts_lowercase(name), after {
    True, ["(", ..] | True, ["/", ..] | True, [",", ..] -> Ok(name)
    _, _ -> Error(Nil)
  }
}

fn is_space(character: String) -> Bool {
  character == " "
  || character == "\t"
  || character == "\n"
  || character == "\r"
}

fn is_erlang_module_char(character: String) -> Bool {
  string.contains("abcdefghijklmnopqrstuvwxyz0123456789_@", character)
}

fn is_identifier_char(character: String) -> Bool {
  string.contains("abcdefghijklmnopqrstuvwxyz0123456789_", character)
}

fn starts_lowercase(text: String) -> Bool {
  case string.pop_grapheme(text) {
    Ok(#(first, _)) -> string.contains("abcdefghijklmnopqrstuvwxyz", first)
    Error(Nil) -> False
  }
}

fn collect_imports(
  imports: List(glance.Definition(glance.Import)),
  acc: Set(#(String, String)),
) -> #(
  Dict(String, List(String)),
  List(String),
  List(String),
  Set(#(String, String)),
) {
  list.fold(imports, #(dict.new(), [], [], acc), fn(state, definition) {
    let #(qualifiers, atom_qualifiers, unqualified_creates, refs) = state
    let imported = definition.definition
    let next_refs =
      list.fold(imported.unqualified_values, refs, fn(found, value) {
        set.insert(found, #(imported.module, value.name))
      })
    let next_unqualified_creates = case imported.module == atom_module {
      False -> unqualified_creates
      True ->
        list.fold(
          imported.unqualified_values,
          unqualified_creates,
          fn(names, value) {
            case value.name == "create" {
              True -> [option.unwrap(value.alias, value.name), ..names]
              False -> names
            }
          },
        )
    }
    case import_qualifier(imported) {
      Ok(qualifier) -> {
        let next_qualifiers =
          add_qualifier(qualifiers, qualifier, imported.module)
        let next_atom_qualifiers = case imported.module == atom_module {
          True -> [qualifier, ..atom_qualifiers]
          False -> atom_qualifiers
        }
        #(
          next_qualifiers,
          next_atom_qualifiers,
          next_unqualified_creates,
          next_refs,
        )
      }
      Error(Nil) -> #(
        qualifiers,
        atom_qualifiers,
        next_unqualified_creates,
        next_refs,
      )
    }
  })
}

fn add_qualifier(
  qualifiers: Dict(String, List(String)),
  qualifier: String,
  module_path: String,
) -> Dict(String, List(String)) {
  dict.upsert(qualifiers, qualifier, fn(existing) {
    case existing {
      Some(modules) -> [module_path, ..modules]
      None -> [module_path]
    }
  })
}

fn import_qualifier(imported: glance.Import) -> Result(String, Nil) {
  case imported.alias {
    Some(glance.Named(alias)) -> Ok(alias)
    Some(glance.Discarded(_)) -> Error(Nil)
    None ->
      string.split(imported.module, "/")
      |> list.last
  }
}

fn collect_expressions(
  module: glance.Module,
  qualifiers: Dict(String, List(String)),
  atom_qualifiers: List(String),
  unqualified_atom_creates: List(String),
  acc: Set(#(String, String)),
) -> Set(#(String, String)) {
  use <- bool.guard(
    dict.is_empty(qualifiers) && unqualified_atom_creates == [],
    acc,
  )
  let check_mfa = atom_qualifiers != [] || unqualified_atom_creates != []
  list.fold(expressions.in_module(module), acc, fn(found, expression) {
    case expression {
      glance.FieldAccess(_, glance.Variable(_, qualifier), member) ->
        insert_qualified_ref(qualifiers, qualifier, member, found)
      glance.Tuple(_, [mod_expr, fn_expr, _]) if check_mfa ->
        insert_atom_mfa_ref(
          mod_expr,
          fn_expr,
          atom_qualifiers,
          unqualified_atom_creates,
          found,
        )
      _ -> found
    }
  })
}

fn insert_qualified_ref(
  qualifiers: Dict(String, List(String)),
  qualifier: String,
  member: String,
  acc: Set(#(String, String)),
) -> Set(#(String, String)) {
  case dict.get(qualifiers, qualifier) {
    Ok(targets) ->
      list.fold(targets, acc, fn(inner, target) {
        set.insert(inner, #(target, member))
      })
    Error(Nil) -> acc
  }
}

fn insert_atom_mfa_ref(
  mod_expr: glance.Expression,
  fn_expr: glance.Expression,
  atom_qualifiers: List(String),
  unqualified_atom_creates: List(String),
  acc: Set(#(String, String)),
) -> Set(#(String, String)) {
  case
    atom_create_literal(mod_expr, atom_qualifiers, unqualified_atom_creates),
    atom_create_literal(fn_expr, atom_qualifiers, unqualified_atom_creates)
  {
    Ok(erlang_module), Ok(function) ->
      insert_erlang_ref(acc, erlang_module, function)
    _, _ -> acc
  }
}

fn atom_create_literal(
  expression: glance.Expression,
  atom_qualifiers: List(String),
  unqualified_atom_creates: List(String),
) -> Result(String, Nil) {
  case expression {
    glance.Call(_, callee, [glance.UnlabelledField(glance.String(_, literal))]) ->
      case is_atom_create(callee, atom_qualifiers, unqualified_atom_creates) {
        True -> Ok(literal)
        False -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn is_atom_create(
  callee: glance.Expression,
  atom_qualifiers: List(String),
  unqualified_atom_creates: List(String),
) -> Bool {
  case callee {
    glance.FieldAccess(_, glance.Variable(_, qualifier), "create") ->
      list.contains(atom_qualifiers, qualifier)
    glance.Variable(_, local) -> list.contains(unqualified_atom_creates, local)
    _ -> False
  }
}

fn collect_externals(
  functions: List(glance.Definition(glance.Function)),
  acc: Set(#(String, String)),
) -> Set(#(String, String)) {
  list.fold(functions, acc, fn(found, definition) {
    list.fold(definition.attributes, found, fn(inner, attribute) {
      case attribute {
        glance.Attribute(
          "external",
          [
            glance.Variable(_, "erlang"),
            glance.String(_, erlang_module),
            glance.String(_, erlang_function),
          ],
        ) -> insert_erlang_ref(inner, erlang_module, erlang_function)
        _ -> inner
      }
    })
  })
}

// ---- Erlang token scanning --------------------------------------------------

type ErlangToken {
  Atom(String)
  Mark(String)
  Integer
  Other
}

fn scan_erlang_tokens(
  tokens: List(ErlangToken),
  acc: Set(#(String, String)),
) -> Set(#(String, String)) {
  case tokens {
    [] -> acc
    [
      Mark("-"),
      Atom("import"),
      Mark("("),
      Atom(module),
      Mark(","),
      Mark("["),
      ..rest
    ] -> {
      let #(next_acc, remaining) = collect_erlang_imports(module, rest, acc)
      scan_erlang_tokens(remaining, next_acc)
    }
    [
      Atom("erlang"),
      Mark(":"),
      Atom("apply"),
      Mark("("),
      Atom(module),
      Mark(","),
      Atom(function),
      Mark(","),
      ..rest
    ]
    | [
        Atom("apply"),
        Mark("("),
        Atom(module),
        Mark(","),
        Atom(function),
        Mark(","),
        ..rest
      ] -> scan_erlang_tokens(rest, insert_erlang_ref(acc, module, function))
    [Atom("rpc"), Mark(":"), Atom(rpc_fn), Mark("("), ..rest]
      if rpc_fn == "call" || rpc_fn == "cast" || rpc_fn == "async_call"
    -> {
      let next_acc = collect_rpc_target(rest, acc)
      scan_erlang_tokens(rest, next_acc)
    }
    [Atom(module), Mark(":"), Atom(function), ..rest] ->
      scan_erlang_tokens(rest, insert_erlang_ref(acc, module, function))
    [Mark("{"), Atom(module), Mark(","), Atom(function), Mark(","), ..rest] ->
      scan_erlang_tokens(rest, insert_erlang_ref(acc, module, function))
    [_, ..rest] -> scan_erlang_tokens(rest, acc)
  }
}

fn collect_erlang_imports(
  module: String,
  tokens: List(ErlangToken),
  acc: Set(#(String, String)),
) -> #(Set(#(String, String)), List(ErlangToken)) {
  case tokens {
    [Atom(function), Mark("/"), Integer, Mark(","), ..rest] ->
      collect_erlang_imports(
        module,
        rest,
        insert_erlang_ref(acc, module, function),
      )
    [Atom(function), Mark("/"), Integer, Mark("]"), ..rest] -> #(
      insert_erlang_ref(acc, module, function),
      rest,
    )
    [Mark("]"), ..rest] -> #(acc, rest)
    _ -> #(acc, tokens)
  }
}

fn collect_rpc_target(
  tokens: List(ErlangToken),
  acc: Set(#(String, String)),
) -> Set(#(String, String)) {
  case after_first_arg(tokens, 0) {
    [Atom(module), Mark(","), Atom(function), Mark(","), ..] ->
      insert_erlang_ref(acc, module, function)
    _ -> acc
  }
}

fn after_first_arg(tokens: List(ErlangToken), depth: Int) -> List(ErlangToken) {
  case tokens {
    [] -> []
    [Mark(","), ..rest] if depth == 0 -> rest
    [Mark(")"), ..] if depth == 0 -> []
    [Mark("("), ..rest]
    | [Mark("["), ..rest]
    | [Mark("{"), ..rest]
    | [Mark("<<"), ..rest] -> after_first_arg(rest, depth + 1)
    [Mark(")"), ..rest]
    | [Mark("]"), ..rest]
    | [Mark("}"), ..rest]
    | [Mark(">>"), ..rest] -> after_first_arg(rest, depth - 1)
    [_, ..rest] -> after_first_arg(rest, depth)
  }
}

fn insert_erlang_ref(
  acc: Set(#(String, String)),
  erlang_module: String,
  function: String,
) -> Set(#(String, String)) {
  set.insert(acc, #(string.replace(erlang_module, "@", "/"), function))
}

fn scanned_decoder() -> decode.Decoder(List(ErlangToken)) {
  use tag <- decode.subfield([0], atom_name_decoder())
  case tag {
    "ok" -> decode.at([1], decode.list(token_decoder()))
    _ -> decode.failure([], expected: "ok")
  }
}

fn token_decoder() -> decode.Decoder(ErlangToken) {
  use tag <- decode.subfield([0], atom_name_decoder())
  case tag {
    "atom" -> {
      use name <- decode.subfield([2], atom_name_decoder())
      decode.success(Atom(name))
    }
    "integer" -> decode.success(Integer)
    ":" | "(" | ")" | "," | "{" | "}" | "[" | "]" | "<<" | ">>" | "-" | "/" ->
      decode.success(Mark(tag))
    _ -> decode.success(Other)
  }
}

fn atom_name_decoder() -> decode.Decoder(String) {
  decode.new_primitive_decoder("Atom", fn(value) {
    case is_atom(value) {
      True -> Ok(atom_to_binary(value))
      False -> Error("")
    }
  })
}

type Charlist

@external(erlang, "unicode", "characters_to_list")
fn to_charlist(text: String) -> Charlist

@external(erlang, "erl_scan", "string")
fn erl_scan_string(characters: Charlist, start_line: Int) -> Dynamic

@external(erlang, "erlang", "is_atom")
fn is_atom(value: Dynamic) -> Bool

@external(erlang, "erlang", "atom_to_binary")
fn atom_to_binary(atom: Dynamic) -> String
