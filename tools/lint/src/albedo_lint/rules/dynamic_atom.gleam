//// Guard against unbounded BEAM atom table growth across first-party source
//// modules (`apps/*/src`, `packages/*/src`, and `extensions/*/src`)
//// (robot-docs/gleam-lint.md, "Dynamic atom creation rule").
////
//// Every dynamic `gleam/erlang/atom.create` (any call whose argument is not a
//// plain string literal, plus pipes, captures, and value references) and every
//// `@external(erlang, "erlang", "binary_to_atom" | "list_to_atom")` binding is
//// refused outside the explicit bounded VM-lifetime `edges` list, which is
//// verified by `albedo-lint --check-allowlists`.

import albedo_lint/capability_table
import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/bool
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string
import glinter/rule
import simplifile

const name = "albedo_dynamic_atom"

const atom_module = "gleam/erlang/atom"

const create_function = "create"

const details =
  "Pass a plain string literal to atom.create(\"...\"), pass a typed constructor for a closed OTP tag, or use atom.get(name) to look up an existing atom without allocating new ones. Add genuinely unavoidable bounded VM-lifetime atom creations to edges in tools/lint/src/albedo_lint/rules/dynamic_atom.gleam with a one-line reason."

/// Which dynamic atom creation form an audited edge permits.
pub type Target {
  /// Non-literal `gleam/erlang/atom.create` call, pipe, capture, or value
  /// reference.
  AtomCreate
  /// `@external(erlang, "erlang", "binary_to_atom")`.
  BinaryToAtom
  /// `@external(erlang, "erlang", "list_to_atom")`.
  ListToAtom
}

/// Source modules allowed to perform specific bounded VM-lifetime dynamic atom
/// creations, by exact module path. Each entry lists the exact targets
/// permitted and why.
pub const edges: List(#(String, List(Target), String)) = [
  #(
    "albedo/lifecycle/boot_code",
    [AtomCreate, ListToAtom],
    "preloads build-time priv/boot-modules.txt and code-path .app/.beam module atoms once at boot",
  ),
  #(
    "albedo/lifecycle/standby",
    [BinaryToAtom],
    "preloads build-time priv/ready-modules.txt and priv/boot-modules.txt module atoms during standby boot",
  ),
  #(
    "albedo/observation/inspection",
    [AtomCreate],
    "creates the once-per-VM opt-in distribution node name and cookie when ALBEDO_INSPECT is set",
  ),
  #(
    "albedo_process/memo",
    [BinaryToAtom],
    "casts the fixed process-name literal albedo_process_memo to process.Name(Message)",
  ),
]

/// A problem found while verifying `edges` against indexed source modules.
pub type EdgeProblem {
  /// An edge target no longer matches any dynamic atom creation in the named
  /// module.
  StaleEdge(module: String, target: Target)
  /// Reading the module's source file failed for a reason other than absence.
  UnreadableFile(path: String, reason: simplifile.FileError)
  /// The module named by `edges` could not be parsed by Glance.
  ParseError(path: String)
}

pub fn rule(index: Index) -> rule.Rule {
  rule_with(index, edges)
}

/// The rule with a given allow-list, for tests.
pub fn rule_with(
  index: Index,
  edge_list: List(#(String, List(Target), String)),
) -> rule.Rule {
  rule.module_rule_from_fn(
    name:,
    default_severity: rule.Warning,
    run: fn(module, source) { check(index, edge_list, module, source) },
  )
}

/// Checks every `#(module, targets, reason)` entry in `edge_list` against the
/// indexed first-party sources, reporting unreadable files, parse errors, and
/// stale edges distinctly.
pub fn stale_edges(
  indexed: Index,
  edge_list: List(#(String, List(Target), String)),
) -> List(EdgeProblem) {
  let needed_modules = list.map(edge_list, fn(edge) { edge.0 }) |> list.unique
  let inspected =
    index.sources(indexed)
    |> list.filter_map(inspect_source(_, needed_modules))
  let indexed_read_errors =
    index.source_read_errors(indexed)
    |> list.filter_map(fn(entry) {
      let #(path, reason) = entry
      use module_name <- result.try(layout.module_of(path))
      case list.contains(needed_modules, module_name) {
        True -> Ok(#(module_name, UnreadableFile(path:, reason:)))
        False -> Error(Nil)
      }
    })
  let parse_errors =
    list.filter_map(inspected, fn(item) {
      case item {
        #(_, Error(path)) -> Ok(ParseError(path))
        _ -> Error(Nil)
      }
    })
  let found_by_module =
    list.fold(inspected, dict.new(), fn(acc, item) {
      case item {
        #(module_name, Ok(targets)) -> {
          let existing = dict.get(acc, module_name) |> result.unwrap([])
          dict.insert(acc, module_name, list.append(existing, targets))
        }
        _ -> acc
      }
    })
  let already_failed =
    list.append(
      list.filter_map(inspected, fn(item) {
        case item {
          #(module_name, Error(_)) -> Ok(module_name)
          _ -> Error(Nil)
        }
      }),
      list.map(indexed_read_errors, fn(item) { item.0 }),
    )
  let fallback_read_errors =
    needed_modules
    |> list.filter(fn(module_name) {
      !dict.has_key(found_by_module, module_name)
      && !list.contains(already_failed, module_name)
    })
    |> list.filter_map(fn(module_name) {
      probe_unreadable_module(indexed, module_name)
      |> result.map(fn(problem) { #(module_name, problem) })
    })
  let read_errors =
    list.append(indexed_read_errors, fallback_read_errors)
    |> list.map(fn(item) { item.1 })
  let failed_modules =
    list.append(
      already_failed,
      list.map(fallback_read_errors, fn(item) { item.0 }),
    )
  let stale =
    list.flat_map(edge_list, fn(edge) {
      let #(module_name, targets, _) = edge
      case list.contains(failed_modules, module_name) {
        True -> []
        False -> {
          let found =
            dict.get(found_by_module, module_name) |> result.unwrap([])
          missing_targets(module_name, targets, found)
        }
      }
    })
  list.flatten([read_errors, parse_errors, stale])
}

pub fn describe_stale(problem: EdgeProblem) -> String {
  case problem {
    StaleEdge(module:, target:) ->
      module
      <> ": "
      <> name
      <> ": the edge entry for "
      <> target_name(target)
      <> " matches no dynamic atom creation. Delete it from tools/lint/src/albedo_lint/rules/dynamic_atom.gleam."
    UnreadableFile(path:, reason:) ->
      path
      <> ": "
      <> name
      <> ": could not read file while checking dynamic_atom edges ("
      <> simplifile.describe_error(reason)
      <> ")."
    ParseError(path) ->
      path
      <> ": "
      <> name
      <> ": could not parse file while checking dynamic_atom edges."
  }
}

fn target_name(target: Target) -> String {
  case target {
    AtomCreate -> "gleam/erlang/atom.create"
    BinaryToAtom -> "erlang:binary_to_atom"
    ListToAtom -> "erlang:list_to_atom"
  }
}

fn probe_unreadable_module(
  indexed: Index,
  module_name: String,
) -> Result(EdgeProblem, Nil) {
  let root = index.root(indexed)
  let top = case string.split(module_name, "/") {
    [first, ..] -> first
    [] -> module_name
  }
  let direct = case string.starts_with(top, "albedo_ext_") {
    True -> [
      "extensions/"
      <> string.drop_start(top, 11)
      <> "/src/"
      <> module_name
      <> ".gleam",
    ]
    False -> [
      "apps/" <> top <> "/src/" <> module_name <> ".gleam",
      "packages/" <> top <> "/src/" <> module_name <> ".gleam",
    ]
  }
  let candidates =
    list.flatten([
      ["src/" <> module_name <> ".gleam"],
      direct,
      list.map(index.workspace_packages(root), fn(package) {
        package <> "/src/" <> module_name <> ".gleam"
      }),
    ])
    |> list.unique
  list.find_map(candidates, fn(path) {
    case simplifile.read(root <> path) {
      Ok(_) | Error(simplifile.Enoent) -> Error(Nil)
      Error(reason) -> Ok(UnreadableFile(path:, reason:))
    }
  })
}

fn inspect_source(
  file: #(String, String),
  needed_modules: List(String),
) -> Result(#(String, Result(List(Target), String)), Nil) {
  let #(path, source) = file
  use module_name <- result.try(layout.module_of(path))
  case list.contains(needed_modules, module_name) {
    False -> Error(Nil)
    True ->
      case glance.module(source) {
        Ok(parsed) ->
          Ok(#(
            module_name,
            Ok(
              dynamic_atom_uses(parsed)
              |> list.map(fn(found) { found.0 })
              |> list.unique,
            ),
          ))
        Error(_) -> Ok(#(module_name, Error(path)))
      }
  }
}

fn missing_targets(
  module_name: String,
  targets: List(Target),
  found: List(Target),
) -> List(EdgeProblem) {
  list.filter_map(targets, fn(target) {
    case list.contains(found, target) {
      True -> Error(Nil)
      False -> Ok(StaleEdge(module_name, target))
    }
  })
}

fn check(
  index: Index,
  edge_list: List(#(String, List(Target), String)),
  module: glance.Module,
  source: String,
) -> List(rule.RuleError) {
  let modules =
    index.paths_of(index, source)
    |> list.filter(layout.is_source)
    |> list.filter_map(layout.module_of)
    |> list.unique
  case modules {
    [] -> []
    _ ->
      dynamic_atom_uses(module)
      |> list.filter_map(fn(found) {
        let #(target, location) = found
        case
          list.any(modules, fn(path) { !allowed_edge(edge_list, path, target) })
        {
          True -> Ok(target_error(target, location))
          False -> Error(Nil)
        }
      })
      |> list.append(untyped_selectors(module))
  }
}

/// The selector argument of these OTP queries has a closed vocabulary. Other
/// arguments (including ETS table names) and foreign replies may contain atoms.
fn untyped_selectors(module: glance.Module) -> List(rule.RuleError) {
  let names = capability_table.names(module)
  list.filter_map(module.functions, fn(definition) {
    let parameters = definition.definition.parameters
    use position <- result.try(
      list.find_map(definition.attributes, selector_position(
        _,
        list.length(parameters),
      )),
    )
    case list.drop(parameters, position) {
      [glance.FunctionParameter(type_: Some(annotation), ..), ..] ->
        raw_selector(names, annotation)
        |> result.map(fn(location) {
          rule.error(
            message: "Raw Atom in a closed OTP selector argument",
            details: "Give the selector a Gleam custom type whose constructors encode the OTP tags and accept it in the external signature.",
            location:,
          )
        })
      _ -> Error(Nil)
    }
  })
}

fn selector_position(
  attribute: glance.Attribute,
  arity: Int,
) -> Result(Int, Nil) {
  case attribute {
    glance.Attribute(
      "external",
      [
        glance.Variable(_, "erlang"),
        glance.String(_, owner),
        glance.String(_, function),
      ],
    ) ->
      case owner, function, arity {
        "erlang", "system_info", 1 -> Ok(0)
        "erlang", "port_info", 2
        | "erlang", "process_info", 2
        | "erlang", "fun_info", 2
        | "ets", "info", 2
        -> Ok(1)
        "binary", "split", 3 -> Ok(2)
        "httpc", "request", 4 | "httpc", "request", 5 -> Ok(0)
        _, _, _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn raw_selector(
  names: capability_table.Names,
  annotation: glance.Type,
) -> Result(glance.Span, Nil) {
  case annotation {
    glance.NamedType(name: "List", module: None, parameters: [item], ..) ->
      raw_selector(names, item)
    glance.NamedType(location:, name:, module:, parameters: []) ->
      case capability_table.lookup(names, module, name) {
        Ok(#("gleam/erlang/atom", "Atom")) -> Ok(location)
        _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn allowed_edge(
  edge_list: List(#(String, List(Target), String)),
  module_path: String,
  target: Target,
) -> Bool {
  list.any(edge_list, fn(edge) {
    edge.0 == module_path && list.contains(edge.1, target)
  })
}

fn target_error(target: Target, location: glance.Span) -> rule.RuleError {
  let message = case target {
    AtomCreate ->
      "gleam/erlang/atom.create called or referenced with a non-literal argument"
    BinaryToAtom ->
      "erlang:binary_to_atom creates atoms dynamically outside reviewed edges"
    ListToAtom ->
      "erlang:list_to_atom creates atoms dynamically outside reviewed edges"
  }
  rule.error(message:, details:, location:)
}

// ---- AST analysis -----------------------------------------------------------

type Context {
  Context(
    qualifiers: Set(String),
    unqualified_creates: Set(String),
    types_with_create: Set(String),
    variants_with_create: Set(String),
  )
}

type Scope {
  Scope(locals: Set(String), record_with_create: Set(String))
}

fn dynamic_atom_uses(module: glance.Module) -> List(#(Target, glance.Span)) {
  let externals = dynamic_atom_externals(module)
  let qualifiers = atom_qualifiers(module)
  let unqualified_creates = unqualified_atom_creates(module)
  let creates = case
    set.is_empty(qualifiers) && set.is_empty(unqualified_creates)
  {
    True -> []
    False -> {
      let #(types_with_create, variants_with_create) =
        local_types_with_create(module)
      let ctx =
        Context(
          qualifiers:,
          unqualified_creates:,
          types_with_create:,
          variants_with_create:,
        )
      let from_functions =
        list.flat_map(module.functions, fn(definition) {
          let scope = function_scope(definition.definition.parameters, ctx)
          walk_statements(definition.definition.body, scope, ctx, [])
          |> list.reverse
        })
      let from_constants =
        list.flat_map(module.constants, fn(definition) {
          let empty = Scope(locals: set.new(), record_with_create: set.new())
          walk_expression(definition.definition.value, empty, ctx, [])
          |> list.reverse
        })
      list.append(from_functions, from_constants)
    }
  }
  list.append(externals, creates)
}

fn dynamic_atom_externals(
  module: glance.Module,
) -> List(#(Target, glance.Span)) {
  list.flat_map(module.functions, fn(definition) {
    let location = definition.definition.location
    list.filter_map(definition.attributes, fn(attribute) {
      case attribute {
        glance.Attribute(
          "external",
          [
            glance.Variable(_, "erlang"),
            glance.String(_, "erlang"),
            glance.String(_, "binary_to_atom"),
          ],
        ) -> Ok(#(BinaryToAtom, location))
        glance.Attribute(
          "external",
          [
            glance.Variable(_, "erlang"),
            glance.String(_, "erlang"),
            glance.String(_, "list_to_atom"),
          ],
        ) -> Ok(#(ListToAtom, location))
        _ -> Error(Nil)
      }
    })
  })
}

fn atom_qualifiers(module: glance.Module) -> Set(String) {
  list.filter_map(module.imports, fn(definition) {
    let imported = definition.definition
    case imported.module == atom_module, imported.alias {
      True, Some(glance.Named(alias)) -> Ok(alias)
      True, None -> Ok("atom")
      _, _ -> Error(Nil)
    }
  })
  |> set.from_list
}

fn unqualified_atom_creates(module: glance.Module) -> Set(String) {
  list.flat_map(module.imports, fn(definition) {
    let imported = definition.definition
    case imported.module == atom_module {
      True ->
        list.filter_map(imported.unqualified_values, fn(value) {
          case value.name == create_function {
            True -> Ok(option.unwrap(value.alias, value.name))
            False -> Error(Nil)
          }
        })
      False -> []
    }
  })
  |> set.from_list
}

/// Local custom type names whose every variant declares a labelled `create`
/// field (giving the type a record accessor), and individual variant
/// constructor names that declare a labelled `create` field. Gleam resolves
/// `var.create` as a record field access only when the accessor exists on that
/// value's type/variant, falling back to an imported module otherwise.
fn local_types_with_create(
  module: glance.Module,
) -> #(Set(String), Set(String)) {
  list.fold(module.custom_types, #(set.new(), set.new()), fn(acc, definition) {
    let #(types, variants) = acc
    let custom = definition.definition
    let next_variants =
      list.fold(custom.variants, variants, fn(vs, variant) {
        case variant_has_create(variant) {
          True -> set.insert(vs, variant.name)
          False -> vs
        }
      })
    let all_have_create =
      custom.variants != [] && list.all(custom.variants, variant_has_create)
    let next_types = case all_have_create {
      True -> set.insert(types, custom.name)
      False -> types
    }
    #(next_types, next_variants)
  })
}

fn variant_has_create(variant: glance.Variant) -> Bool {
  list.any(variant.fields, fn(field) {
    case field {
      glance.LabelledVariantField(label:, ..) -> label == create_function
      glance.UnlabelledVariantField(_) -> False
    }
  })
}

fn function_scope(
  parameters: List(glance.FunctionParameter),
  ctx: Context,
) -> Scope {
  list.fold(
    parameters,
    Scope(locals: set.new(), record_with_create: set.new()),
    fn(scope, parameter) {
      case parameter.name {
        glance.Named(var) -> bind_typed_var(scope, var, parameter.type_, ctx)
        glance.Discarded(_) -> scope
      }
    },
  )
}

fn bind_typed_var(
  scope: Scope,
  var: String,
  annotation: Option(glance.Type),
  ctx: Context,
) -> Scope {
  let locals = set.insert(scope.locals, var)
  let record_with_create = case is_local_record_with_create(annotation, ctx) {
    True -> set.insert(scope.record_with_create, var)
    False -> set.delete(scope.record_with_create, var)
  }
  Scope(locals:, record_with_create:)
}

fn bind_fn_parameters(
  scope: Scope,
  parameters: List(glance.FnParameter),
  ctx: Context,
) -> Scope {
  list.fold(parameters, scope, fn(acc, parameter) {
    case parameter.name {
      glance.Named(var) -> bind_typed_var(acc, var, parameter.type_, ctx)
      glance.Discarded(_) -> acc
    }
  })
}

fn bind_use_patterns(
  scope: Scope,
  patterns: List(glance.UsePattern),
  ctx: Context,
) -> Scope {
  list.fold(patterns, scope, fn(acc, use_pattern) {
    case use_pattern.pattern {
      glance.PatternVariable(_, var) ->
        bind_typed_var(acc, var, use_pattern.annotation, ctx)
      pattern -> bind_pattern(acc, pattern)
    }
  })
}

fn bind_assignment(
  scope: Scope,
  pattern: glance.Pattern,
  annotation: Option(glance.Type),
  value: glance.Expression,
  ctx: Context,
) -> Scope {
  case pattern {
    glance.PatternVariable(_, var) -> {
      let locals = set.insert(scope.locals, var)
      let is_record =
        is_local_record_with_create(annotation, ctx)
        || is_record_value(value, scope, ctx)
      let record_with_create = case is_record {
        True -> set.insert(scope.record_with_create, var)
        False -> set.delete(scope.record_with_create, var)
      }
      Scope(locals:, record_with_create:)
    }
    _ -> bind_pattern(scope, pattern)
  }
}

fn is_local_record_with_create(
  annotation: Option(glance.Type),
  ctx: Context,
) -> Bool {
  case annotation {
    Some(glance.NamedType(name: type_name, module: None, ..)) ->
      set.contains(ctx.types_with_create, type_name)
    _ -> False
  }
}

fn is_record_value(
  expression: glance.Expression,
  scope: Scope,
  ctx: Context,
) -> Bool {
  case expression {
    glance.Call(_, glance.Variable(_, constructor), _)
    | glance.RecordUpdate(module: None, constructor:, ..) ->
      set.contains(ctx.variants_with_create, constructor)
    glance.Variable(_, name) ->
      set.contains(ctx.variants_with_create, name)
      || set.contains(scope.record_with_create, name)
    _ -> False
  }
}

fn bind_var(scope: Scope, var: String) -> Scope {
  Scope(
    locals: set.insert(scope.locals, var),
    record_with_create: set.delete(scope.record_with_create, var),
  )
}

fn bind_pattern(scope: Scope, pattern: glance.Pattern) -> Scope {
  case pattern {
    glance.PatternVariable(_, var) -> bind_var(scope, var)
    glance.PatternAssignment(_, inner, var) ->
      bind_pattern(bind_var(scope, var), inner)
    glance.PatternTuple(_, elements) -> list.fold(elements, scope, bind_pattern)
    glance.PatternList(_, elements, tail) -> {
      let scope = list.fold(elements, scope, bind_pattern)
      case tail {
        Some(rest) -> bind_pattern(scope, rest)
        None -> scope
      }
    }
    glance.PatternVariant(arguments:, ..) ->
      list.fold(arguments, scope, fn(acc, field) {
        case field {
          glance.LabelledField(item:, ..) | glance.UnlabelledField(item) ->
            bind_pattern(acc, item)
          glance.ShorthandField(label:, ..) -> bind_var(acc, label)
        }
      })
    glance.PatternConcatenate(_, _, prefix, rest) -> {
      let scope = case prefix {
        Some(glance.Named(var)) -> bind_var(scope, var)
        _ -> scope
      }
      case rest {
        glance.Named(var) -> bind_var(scope, var)
        glance.Discarded(_) -> scope
      }
    }
    glance.PatternBitString(_, segments) ->
      list.fold(segments, scope, fn(acc, segment) {
        bind_pattern(acc, segment.0)
      })
    glance.PatternInt(..)
    | glance.PatternFloat(..)
    | glance.PatternString(..)
    | glance.PatternDiscard(..) -> scope
  }
}

fn bind_clause_patterns(
  scope: Scope,
  patterns: List(List(glance.Pattern)),
) -> Scope {
  list.fold(patterns, scope, fn(acc, alternative) {
    list.fold(alternative, acc, bind_pattern)
  })
}

fn is_atom_create_ref(
  expression: glance.Expression,
  scope: Scope,
  ctx: Context,
) -> Bool {
  case expression {
    glance.FieldAccess(_, glance.Variable(_, qualifier), label)
      if label == create_function
    ->
      set.contains(ctx.qualifiers, qualifier)
      && !set.contains(scope.record_with_create, qualifier)
    glance.Variable(_, var) -> is_unqualified_create(var, scope, ctx)
    _ -> False
  }
}

fn is_unqualified_create(var: String, scope: Scope, ctx: Context) -> Bool {
  set.contains(ctx.unqualified_creates, var) && !set.contains(scope.locals, var)
}

fn is_single_string_literal(
  arguments: List(glance.Field(glance.Expression)),
) -> Bool {
  case arguments {
    [glance.UnlabelledField(glance.String(..))] -> True
    [glance.LabelledField(item: glance.String(..), ..)] -> True
    _ -> False
  }
}

fn is_atom_create_pipe_target(
  right: glance.Expression,
  scope: Scope,
  ctx: Context,
) -> Bool {
  use <- bool.guard(is_atom_create_ref(right, scope, ctx), True)
  case right {
    glance.FnCapture(_, _, callee, [], []) ->
      is_atom_create_ref(callee, scope, ctx)
    _ -> False
  }
}

fn walk_statements(
  statements: List(glance.Statement),
  scope: Scope,
  ctx: Context,
  acc: List(#(Target, glance.Span)),
) -> List(#(Target, glance.Span)) {
  case statements {
    [] -> acc
    [statement, ..rest] ->
      case statement {
        glance.Expression(expression) -> {
          let acc = walk_expression(expression, scope, ctx, acc)
          walk_statements(rest, scope, ctx, acc)
        }
        glance.Assert(_, expression, message) -> {
          let acc = walk_expression(expression, scope, ctx, acc)
          let acc = walk_optional(message, scope, ctx, acc)
          walk_statements(rest, scope, ctx, acc)
        }
        glance.Assignment(kind:, pattern:, annotation:, value:, ..) -> {
          let acc = walk_expression(value, scope, ctx, acc)
          let acc = case kind {
            glance.LetAssert(message) -> walk_optional(message, scope, ctx, acc)
            glance.Let -> acc
          }
          let next_scope =
            bind_assignment(scope, pattern, annotation, value, ctx)
          walk_statements(rest, next_scope, ctx, acc)
        }
        glance.Use(_, patterns, function) -> {
          let acc = walk_expression(function, scope, ctx, acc)
          let next_scope = bind_use_patterns(scope, patterns, ctx)
          walk_statements(rest, next_scope, ctx, acc)
        }
      }
  }
}

fn walk_optional(
  expression: Option(glance.Expression),
  scope: Scope,
  ctx: Context,
  acc: List(#(Target, glance.Span)),
) -> List(#(Target, glance.Span)) {
  case expression {
    Some(expr) -> walk_expression(expr, scope, ctx, acc)
    None -> acc
  }
}

fn walk_fields(
  fields: List(glance.Field(glance.Expression)),
  scope: Scope,
  ctx: Context,
  acc: List(#(Target, glance.Span)),
) -> List(#(Target, glance.Span)) {
  list.fold(fields, acc, fn(acc, field) {
    case field {
      glance.LabelledField(item:, ..) | glance.UnlabelledField(item) ->
        walk_expression(item, scope, ctx, acc)
      glance.ShorthandField(label:, location:) ->
        case is_unqualified_create(label, scope, ctx) {
          True -> [#(AtomCreate, location), ..acc]
          False -> acc
        }
    }
  })
}

fn walk_expression(
  expression: glance.Expression,
  scope: Scope,
  ctx: Context,
  acc: List(#(Target, glance.Span)),
) -> List(#(Target, glance.Span)) {
  case expression {
    glance.Int(..) | glance.Float(..) | glance.String(..) -> acc
    glance.Variable(span, var) ->
      case is_unqualified_create(var, scope, ctx) {
        True -> [#(AtomCreate, span), ..acc]
        False -> acc
      }
    glance.FieldAccess(span, container, _) ->
      case is_atom_create_ref(expression, scope, ctx) {
        True -> [#(AtomCreate, span), ..acc]
        False -> walk_expression(container, scope, ctx, acc)
      }
    glance.Call(span, callee, arguments) ->
      case is_atom_create_ref(callee, scope, ctx) {
        True ->
          case is_single_string_literal(arguments) {
            True -> acc
            False ->
              walk_fields(arguments, scope, ctx, [#(AtomCreate, span), ..acc])
          }
        False -> {
          let acc = walk_expression(callee, scope, ctx, acc)
          walk_fields(arguments, scope, ctx, acc)
        }
      }
    glance.BinaryOperator(span, glance.Pipe, left, right) ->
      case is_atom_create_pipe_target(right, scope, ctx) {
        True ->
          case left {
            glance.String(..) -> acc
            _ -> walk_expression(left, scope, ctx, [#(AtomCreate, span), ..acc])
          }
        False -> {
          let acc = walk_expression(left, scope, ctx, acc)
          walk_expression(right, scope, ctx, acc)
        }
      }
    glance.FnCapture(span, _, callee, before, after) ->
      case is_atom_create_ref(callee, scope, ctx) {
        True -> {
          let acc = [#(AtomCreate, span), ..acc]
          let acc = walk_fields(before, scope, ctx, acc)
          walk_fields(after, scope, ctx, acc)
        }
        False -> {
          let acc = walk_expression(callee, scope, ctx, acc)
          let acc = walk_fields(before, scope, ctx, acc)
          walk_fields(after, scope, ctx, acc)
        }
      }
    glance.BinaryOperator(_, _, left, right) -> {
      let acc = walk_expression(left, scope, ctx, acc)
      walk_expression(right, scope, ctx, acc)
    }
    glance.NegateInt(_, value) | glance.NegateBool(_, value) ->
      walk_expression(value, scope, ctx, acc)
    glance.Block(_, body) -> walk_statements(body, scope, ctx, acc)
    glance.Panic(_, message) | glance.Todo(_, message) ->
      walk_optional(message, scope, ctx, acc)
    glance.Tuple(_, elements) ->
      list.fold(elements, acc, fn(acc, element) {
        walk_expression(element, scope, ctx, acc)
      })
    glance.List(_, elements, rest) -> {
      let acc =
        list.fold(elements, acc, fn(acc, element) {
          walk_expression(element, scope, ctx, acc)
        })
      walk_optional(rest, scope, ctx, acc)
    }
    glance.Fn(arguments:, body:, ..) -> {
      let fn_scope = bind_fn_parameters(scope, arguments, ctx)
      walk_statements(body, fn_scope, ctx, acc)
    }
    glance.RecordUpdate(span, record:, fields:, ..) -> {
      let acc = walk_expression(record, scope, ctx, acc)
      walk_record_update_fields(span, fields, scope, ctx, acc)
    }
    glance.TupleIndex(_, tuple, _) -> walk_expression(tuple, scope, ctx, acc)
    glance.BitString(_, segments) ->
      list.fold(segments, acc, fn(acc, segment) {
        let acc = walk_expression(segment.0, scope, ctx, acc)
        list.fold(segment.1, acc, fn(acc, option) {
          case option {
            glance.SizeValueOption(size) ->
              walk_expression(size, scope, ctx, acc)
            _ -> acc
          }
        })
      })
    glance.Case(_, subjects, clauses) -> {
      let acc =
        list.fold(subjects, acc, fn(acc, subject) {
          walk_expression(subject, scope, ctx, acc)
        })
      list.fold(clauses, acc, fn(acc, clause) {
        let clause_scope = bind_clause_patterns(scope, clause.patterns)
        let acc = walk_optional(clause.guard, clause_scope, ctx, acc)
        walk_expression(clause.body, clause_scope, ctx, acc)
      })
    }
    glance.Echo(_, value, message) -> {
      let acc = walk_optional(value, scope, ctx, acc)
      walk_optional(message, scope, ctx, acc)
    }
  }
}

fn walk_record_update_fields(
  span: glance.Span,
  fields: List(glance.RecordUpdateField(glance.Expression)),
  scope: Scope,
  ctx: Context,
  acc: List(#(Target, glance.Span)),
) -> List(#(Target, glance.Span)) {
  list.fold(fields, acc, fn(acc, field) {
    case field.item {
      Some(item) -> walk_expression(item, scope, ctx, acc)
      None ->
        case is_unqualified_create(field.label, scope, ctx) {
          True -> [#(AtomCreate, span), ..acc]
          False -> acc
        }
    }
  })
}
