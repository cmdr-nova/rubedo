//// `albedo_env/log` (in core daemon modules) and `albedo_sdk/log` (in SDK and
//// extension modules) own daemon and extension diagnostic logging
//// (robot-docs/gleam-lint.md, "Logging ownership rule"). Modules that write
//// genuine CLI output, stdout protocols, startup banners, or exact stderr
//// contracts before halting, or sit below `albedo_env`, are listed in `edges`
//// per `gleam/io` function with a reason.

import albedo_lint/expressions
import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import glinter/rule

const name = "albedo_logging_owner"

const io_module = "gleam/io"

const io_functions = ["print", "print_error", "println", "println_error"]

/// Source modules allowed to call specific `gleam/io` output functions, by
/// module path. Each entry names the exact `gleam/io` functions permitted and
/// why.
pub const edges = [
  #(
    "albedo/lifecycle/server",
    ["println"],
    "prints daemon startup stage banners to stdout",
  ),
  #(
    "albedo/lifecycle/maintenance",
    ["println"],
    "prints periodic expiry and kernel-budget summaries to stdout",
  ),
  #(
    "albedo/lifecycle/boot_code",
    ["println"],
    "prints early boot code snapshot and preload progress to stdout",
  ),
  #(
    "albedo/lifecycle/lifecycle",
    ["println_error"],
    "prints fatal startup refusals and parent-exit notices to stderr before halt",
  ),
  #(
    "albedo/storage/storage_cli",
    ["println", "println_error"],
    "CLI subcommand writing JSON protocol responses to stdout and CLI errors to stderr",
  ),
  #(
    "albedo/observation/inspection",
    ["println"],
    "prints the inspect node banner parsed by inspection callers",
  ),
  #(
    "albedo/kernel/restart_log",
    ["println"],
    "writes structured kernel restart lines to stdout",
  ),
  #(
    "albedo/session/registry",
    ["println"],
    "prints startup migration progress and exact shutdown drain lines asserted by e2e",
  ),
  #(
    "albedo_sdk/startup",
    ["println"],
    "prints opt-in startup timing lines to stdout",
  ),
  #(
    "albedo_sqlite/checkpoint",
    ["println_error"],
    "albedo_sqlite does not depend on albedo_env",
  ),
]

/// A problem found while verifying `edges` against indexed source modules.
pub type EdgeProblem {
  /// An edge function no longer matches any `gleam/io` reference or
  /// unqualified import in the named module.
  StaleEdge(module: String, function: String)
  /// The module named by `edges` could not be parsed by Glance.
  ParseError(path: String)
}

/// Checks every `#(module, functions, reason)` entry in `edge_list` against
/// the indexed first-party sources, reporting stale edges and parse errors.
pub fn stale_edges(
  index: Index,
  edge_list: List(#(String, List(String), String)),
) -> List(EdgeProblem) {
  let needed_modules = list.map(edge_list, fn(edge) { edge.0 }) |> list.unique
  let inspected =
    index.sources(index)
    |> list.filter_map(inspect_source(_, needed_modules))
  let parse_errors =
    list.filter_map(inspected, fn(item) {
      case item {
        #(_, Error(path)) -> Ok(ParseError(path))
        _ -> Error(Nil)
      }
    })
  let failed_modules =
    list.filter_map(inspected, fn(item) {
      case item {
        #(module_name, Error(_)) -> Ok(module_name)
        _ -> Error(Nil)
      }
    })
  let found_by_module =
    list.fold(inspected, dict.new(), fn(acc, item) {
      case item {
        #(module_name, Ok(functions)) -> {
          let existing = dict.get(acc, module_name) |> result.unwrap([])
          dict.insert(acc, module_name, list.append(existing, functions))
        }
        _ -> acc
      }
    })
  let stale =
    list.flat_map(edge_list, fn(edge) {
      let #(module_name, functions, _) = edge
      case list.contains(failed_modules, module_name) {
        True -> []
        False -> {
          let found =
            dict.get(found_by_module, module_name) |> result.unwrap([])
          missing_functions(module_name, functions, found)
        }
      }
    })
  list.append(parse_errors, stale)
}

fn inspect_source(
  file: #(String, String),
  needed_modules: List(String),
) -> Result(#(String, Result(List(String), String)), Nil) {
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
              io_uses(parsed)
              |> list.map(fn(found) { found.0 })
              |> list.unique,
            ),
          ))
        Error(_) -> Ok(#(module_name, Error(path)))
      }
  }
}

fn missing_functions(
  module_name: String,
  functions: List(String),
  found: List(String),
) -> List(EdgeProblem) {
  list.filter_map(functions, fn(function) {
    case list.contains(found, function) {
      True -> Error(Nil)
      False -> Ok(StaleEdge(module_name, function))
    }
  })
}

pub fn describe_stale(problem: EdgeProblem) -> String {
  case problem {
    StaleEdge(module:, function:) ->
      module
      <> ": "
      <> name
      <> ": the edge entry for gleam/io."
      <> function
      <> " matches no call, reference, or unqualified import. Delete it from tools/lint/src/albedo_lint/rules/logging_owner.gleam."
    ParseError(path) ->
      path
      <> ": "
      <> name
      <> ": could not parse file while checking logging_owner edges."
  }
}

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name:,
    default_severity: rule.Warning,
    run: fn(module, source) {
      let modules =
        index.paths_of(index, source)
        |> list.filter(layout.is_source)
        |> list.filter_map(layout.module_of)
        |> list.unique
      case modules {
        [] -> []
        _ -> check_module_io(module, modules)
      }
    },
  )
}

fn check_module_io(
  module: glance.Module,
  modules: List(String),
) -> List(rule.RuleError) {
  io_uses(module)
  |> list.filter_map(fn(found) {
    let #(function, location) = found
    case list.any(modules, fn(path) { !allowed_edge(path, function) }) {
      True -> Ok(io_error(function, location))
      False -> Error(Nil)
    }
  })
}

fn allowed_edge(path: String, function: String) -> Bool {
  list.any(edges, fn(edge) {
    layout.within(path, edge.0) && list.contains(edge.1, function)
  })
}

fn io_uses(module: glance.Module) -> List(#(String, glance.Span)) {
  let qualifiers = import_qualifiers(module)
  let unqualified =
    list.flat_map(module.imports, fn(definition) {
      let imported = definition.definition
      case imported.module == io_module {
        True ->
          list.filter_map(imported.unqualified_values, fn(value) {
            case list.contains(io_functions, value.name) {
              True -> Ok(#(value.name, imported.location))
              False -> Error(Nil)
            }
          })
        False -> []
      }
    })
  // Every `qualifier.member` naming a `gleam/io` import counts, even when a
  // local shares the qualifier: Gleam falls back to the module when the
  // local's type has no such field, and the lint has no types to tell them
  // apart.
  let qualified =
    list.flat_map(expressions.in_module(module), fn(expression) {
      case expression {
        glance.FieldAccess(span, glance.Variable(_, qualifier), function) ->
          case
            list.contains(qualifiers, qualifier)
            && list.contains(io_functions, function)
          {
            True -> [#(function, span)]
            False -> []
          }
        _ -> []
      }
    })
  list.append(unqualified, qualified)
}

fn import_qualifiers(module: glance.Module) -> List(String) {
  list.filter_map(module.imports, fn(definition) {
    let imported = definition.definition
    case imported.module == io_module, imported.alias {
      True, Some(glance.Named(alias)) -> Ok(alias)
      True, None -> Ok("io")
      _, _ -> Error(Nil)
    }
  })
}

fn io_error(function: String, location: glance.Span) -> rule.RuleError {
  rule.error(
    message: "gleam/io." <> function <> " bypasses the daemon logger",
    details: "Use albedo_env/log in core daemon modules or albedo_sdk/log in SDK and extension modules instead of direct gleam/io output.",
    location:,
  )
}
