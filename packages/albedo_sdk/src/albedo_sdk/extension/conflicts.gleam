//// Pure conflict and deduplication checks for extension capabilities, routes,
//// and Python module declarations.

import gleam/list
import gleam/option.{type Option}
import gleam/set
import gleam/string

/// Whether any tool name or command name repeats, or any route namespace
/// overlaps another (including an empty route or dot-prefix overlap).
@internal
pub fn duplicate_capabilities(
  tools: List(String),
  namespaces: List(String),
  commands: List(String),
) -> Bool {
  tools != list.unique(tools)
  || overlapping_routes(namespaces)
  || commands != list.unique(commands)
}

/// Why these Python module declarations cannot load together: a module
/// declared by two contributions without every contributor placing it in
/// `shared_python_modules`, or a module mixed between exclusive and shared.
@internal
pub fn module_clash(
  contributions: List(#(String, List(String), List(String))),
) -> Option(String) {
  let declarations =
    list.flat_map(contributions, fn(item) {
      let #(extension, exclusive_modules, shared_modules) = item
      let exclusive =
        list.map(exclusive_modules, fn(module) {
          #(canonical_module(module), extension, False)
        })
      let shared =
        list.map(shared_modules, fn(module) {
          #(canonical_module(module), extension, True)
        })
      list.append(exclusive, shared)
    })
  declarations
  |> list.find_map(fn(entry) {
    let #(module, extension, _) = entry
    let matches = list.filter(declarations, fn(other) { other.0 == module })
    let any_exclusive = list.any(matches, fn(other) { !other.2 })
    let any_shared = list.any(matches, fn(other) { other.2 })
    let owners =
      matches
      |> list.map(fn(other) { other.1 })
      |> list.unique
    case any_exclusive, owners, any_shared {
      True, [first, second, ..], _ ->
        Ok(
          "python module "
          <> module
          <> " comes from both "
          <> first
          <> " and "
          <> second,
        )
      True, [_], True ->
        Ok(
          "python module "
          <> module
          <> " cannot be declared as both exclusive and shared by "
          <> extension,
        )
      True, [_], False ->
        case list.length(matches) > 1 {
          True ->
            Ok(
              "python module "
              <> module
              <> " comes from both "
              <> extension
              <> " and "
              <> extension,
            )
          False -> Error(Nil)
        }
      True, [], _ | False, _, _ -> Error(Nil)
    }
  })
  |> option.from_result
}

/// Deduplicate `modules` by canonical module name while preserving the first
/// occurrence's spelling.
@internal
pub fn unique_python_modules(modules: List(String)) -> List(String) {
  let #(kept, _) =
    list.fold(modules, #([], set.new()), fn(acc, module) {
      let #(kept, seen) = acc
      let canonical = canonical_module(module)
      case set.contains(seen, canonical) {
        True -> acc
        False -> #([module, ..kept], set.insert(seen, canonical))
      }
    })
  list.reverse(kept)
}

fn canonical_module(name: String) -> String {
  case name, string.contains(name, ".") {
    "hook", _ | "albedo_hook", _ | "albedo_plugins.hook", _ -> "albedo_hook"
    _, True -> name
    _, False -> "albedo_plugins." <> name
  }
}

fn overlapping_routes(routes: List(String)) -> Bool {
  case routes {
    [] -> False
    [route, ..rest] ->
      route == ""
      || list.any(rest, fn(other) {
        route == other
        || string.starts_with(route, other <> ".")
        || string.starts_with(other, route <> ".")
      })
      || overlapping_routes(rest)
  }
}
