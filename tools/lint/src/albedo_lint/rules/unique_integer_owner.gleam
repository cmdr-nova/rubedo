//// `albedo_process` owns `erlang:unique_integer` across albedo and its
//// workspace packages (robot-docs/gleam-lint.md, "Unique integer ownership
//// rule"). The sole lower-tier package module below `albedo_process` is
//// listed in `edges` with a reason and verified by
//// `albedo-lint --check-allowlists`.

import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/dict
import gleam/list
import gleam/result
import gleam/string
import glinter/rule
import simplifile

const name = "albedo_unique_integer_owner"

const owner = "albedo_process"

/// Source modules outside `albedo_process` allowed to declare
/// `@external(erlang, "erlang", "unique_integer")`, by module path with reason.
pub const edges = [
  #(
    "albedo_bytes/ids",
    "albedo_bytes sits at tier 1 below albedo_process (tier 2) and exposes unique_int() without inverting package layers",
  ),
]

/// A problem found while verifying `edges` against indexed source modules.
pub type EdgeProblem {
  /// An edge module no longer declares `@external(erlang, "erlang", "unique_integer")`.
  StaleEdge(module: String)
  /// Reading the module's source file failed for a reason other than absence.
  UnreadableFile(path: String, reason: simplifile.FileError)
  /// The module named by `edges` could not be parsed by Glance.
  ParseError(path: String)
}

/// Checks every `#(module, reason)` entry in `edge_list` against the indexed
/// first-party sources, reporting unreadable files, parse errors, and stale
/// edges distinctly.
pub fn stale_edges(
  indexed: Index,
  edge_list: List(#(String, String)),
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
        #(module_name, Ok(has_external)) -> {
          let existing = dict.get(acc, module_name) |> result.unwrap(False)
          dict.insert(acc, module_name, existing || has_external)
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
    list.filter_map(edge_list, fn(edge) {
      let #(module_name, _) = edge
      case
        list.contains(failed_modules, module_name)
        || result.unwrap(dict.get(found_by_module, module_name), False)
      {
        True -> Error(Nil)
        False -> Ok(StaleEdge(module_name))
      }
    })
  list.flatten([read_errors, parse_errors, stale])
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
) -> Result(#(String, Result(Bool, String)), Nil) {
  let #(path, source) = file
  use module_name <- result.try(layout.module_of(path))
  case list.contains(needed_modules, module_name) {
    False -> Error(Nil)
    True ->
      case glance.module(source) {
        Ok(parsed) ->
          Ok(#(module_name, Ok(unique_integer_externals(parsed) != [])))
        Error(_) -> Ok(#(module_name, Error(path)))
      }
  }
}

pub fn describe_stale(problem: EdgeProblem) -> String {
  case problem {
    StaleEdge(module:) ->
      module
      <> ": "
      <> name
      <> ": the edge entry for erlang:unique_integer matches no @external declaration. Delete it from tools/lint/src/albedo_lint/rules/unique_integer_owner.gleam."
    UnreadableFile(path:, reason:) ->
      path
      <> ": "
      <> name
      <> ": could not read file while checking unique_integer_owner edges ("
      <> simplifile.describe_error(reason)
      <> ")."
    ParseError(path) ->
      path
      <> ": "
      <> name
      <> ": could not parse file while checking unique_integer_owner edges."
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
        |> list.filter(fn(path) { path != owner })
      case list.any(modules, fn(path) { !allowed_edge(path) }) {
        False -> []
        True -> check_module(module)
      }
    },
  )
}

fn check_module(module: glance.Module) -> List(rule.RuleError) {
  unique_integer_externals(module)
  |> list.map(unique_integer_error)
}

fn allowed_edge(path: String) -> Bool {
  list.any(edges, fn(edge) { layout.within(path, edge.0) })
}

fn unique_integer_externals(module: glance.Module) -> List(glance.Span) {
  list.flat_map(module.functions, function_unique_integer_externals)
}

fn function_unique_integer_externals(
  definition: glance.Definition(glance.Function),
) -> List(glance.Span) {
  let location = definition.definition.location
  list.filter_map(definition.attributes, fn(attribute) {
    case attribute {
      glance.Attribute(
        "external",
        [
          glance.Variable(_, "erlang"),
          glance.String(_, "erlang"),
          glance.String(_, "unique_integer"),
        ],
      ) -> Ok(location)
      _ -> Error(Nil)
    }
  })
}

fn unique_integer_error(location: glance.Span) -> rule.RuleError {
  rule.error(
    message: "erlang:unique_integer is declared outside albedo_process",
    details: "Use albedo_process.unique_integer, unique_positive_integer, or unique_monotonic_positive_integer instead of declaring direct erlang:unique_integer externals.",
    location:,
  )
}
