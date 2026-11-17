//// Extensions reach the daemon's store through their own `sdk/storage`
//// handle, not the shared `sdk/store` (robot-docs/extensions.md). Only the
//// host builds a handle, grants it feature owners, declares its
//// capabilities, or binds it to a session, so `storage.new`,
//// `storage.host`, `storage.grant`, `storage.declare`, and `storage.bind`
//// are refused in extension code. `storage.ledger` hands
//// back the shared store, and `storage.core` the operations over core's
//// tables that the SDK functions run after their capability checks, so
//// both are refused too: SDK operations take the handle. Only a public feature module declares its owner with
//// `storage.owned_by`.
////
//// The SDK readers in `host_readers` take a raw connection and read a
//// session's stored data. With no handle to check, they would let any
//// callback that holds a connection read another session's history or
//// family, so only core calls them, and a use in extension code is refused
//// too.

import albedo_lint/index.{type Index}
import albedo_lint/layout
import albedo_lint/rules/extension_cross_import
import glance
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import glinter/rule

const store = "albedo/harness/sdk/store"

const storage = "albedo/harness/sdk/storage"

/// The `sdk/storage` functions only the host calls.
const host_only = ["new", "host", "grant", "declare", "bind", "ledger", "core"]

/// SDK functions that read a session's stored data through a raw
/// connection, which no capability check covers: the module and the
/// function. Extensions use the handle-taking reads instead
/// (`capability.session_functions`, `capability.functions`).
pub const host_readers = [
  #("albedo/harness/sdk/history", "read_info"),
  #("albedo/harness/sdk/history", "snapshot_in"),
  #("albedo/harness/sdk/request_history", "last_turn_in"),
  #("albedo/harness/sdk/family", "member_in"),
  #("albedo/harness/kernel/journal", "traces_in"),
  #("albedo/harness/kernel/journal", "session_hashes"),
]

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_extension_raw_store",
    default_severity: rule.Warning,
    run: fn(module, source) {
      let paths =
        index.paths_of(index, source)
        |> list.filter(fn(path) { layout.extension_of(path) |> is_ok })
      case paths {
        [] -> []
        _ -> {
          let imports =
            list.map(raw_imports(module), fn(location) {
              rule.error(
                message: store <> " gives an extension the shared store",
                details: "Use the storage.Storage handle in your context and the albedo/harness/sdk/storage operations.",
                location:,
              )
            })
          let public =
            list.all(paths, fn(path) {
              list.contains(
                extension_cross_import.public_modules,
                module_name(path),
              )
            })
          list.flatten([
            imports,
            constructions(module, source, public),
            readers(module, source),
          ])
        }
      }
    },
  )
}

/// `albedo/x/y` for `src/albedo/x/y.gleam`.
fn module_name(path: String) -> String {
  path
  |> string.drop_start(4)
  |> string.drop_end(6)
}

fn is_ok(value: Result(a, b)) -> Bool {
  case value {
    Ok(_) -> True
    Error(_) -> False
  }
}

/// Where the module imports `sdk/store`.
pub fn raw_imports(module: glance.Module) -> List(glance.Span) {
  list.filter_map(module.imports, fn(definition) {
    case definition.definition.module == store {
      True -> Ok(definition.definition.location)
      False -> Error(Nil)
    }
  })
}

/// Every use of a host-only `sdk/storage` function, qualified under any
/// alias or imported unqualified: `host_only` everywhere, and `owned_by`
/// outside a public feature module.
fn constructions(
  module: glance.Module,
  source: String,
  public: Bool,
) -> List(rule.RuleError) {
  let refused = case public {
    True -> host_only
    False -> ["owned_by", ..host_only]
  }
  let qualifiers =
    list.filter_map(module.imports, fn(definition) {
      let imported = definition.definition
      case imported.module == storage, imported.alias {
        True, Some(glance.Named(alias)) -> Ok(alias)
        True, None -> Ok("storage")
        _, _ -> Error(Nil)
      }
    })
  let unqualified =
    list.flat_map(module.imports, fn(definition) {
      let imported = definition.definition
      case imported.module == storage {
        True ->
          list.filter_map(imported.unqualified_values, fn(value) {
            case list.contains(refused, value.name) {
              True -> Ok(forged(value.name, imported.location))
              False -> Error(Nil)
            }
          })
        False -> []
      }
    })
  let schema =
    rule.new(name: "albedo_extension_raw_store")
    |> rule.with_simple_expression_visitor(visitor: fn(expression, span) {
      case expression {
        glance.FieldAccess(_, glance.Variable(_, qualifier), function) ->
          case
            list.contains(qualifiers, qualifier)
            && list.contains(refused, function)
          {
            True -> [forged(function, span)]
            False -> []
          }
        _ -> []
      }
    })
  list.append(unqualified, rule.visit_module(module:, schema:, source:).0)
}

/// Every use of a `host_readers` function, qualified under any alias or
/// imported unqualified, called, captured, or passed as a value.
fn readers(module: glance.Module, source: String) -> List(rule.RuleError) {
  let refusal = fn(path, function, location) {
    rule.error(
      message: path
        <> "."
        <> function
        <> " reads a session's stored data through a raw connection",
      details: "Only core calls it: no capability check covers a connection. Read through the handle-taking SDK function instead, such as history.get, history.snapshot, or request_history.last_turn, which check the session against the handle (robot-docs/extensions.md, \"Extension capabilities\").",
      location:,
    )
  }
  let qualifiers =
    list.filter_map(module.imports, fn(definition) {
      let imported = definition.definition
      case list.any(host_readers, fn(entry) { entry.0 == imported.module }) {
        False -> Error(Nil)
        True ->
          case imported.alias {
            Some(glance.Named(alias)) -> Ok(#(alias, imported.module))
            Some(glance.Discarded(_)) -> Error(Nil)
            None ->
              string.split(imported.module, "/")
              |> list.last
              |> result.map(fn(last) { #(last, imported.module) })
          }
      }
    })
  let unqualified =
    list.flat_map(module.imports, fn(definition) {
      let imported = definition.definition
      list.filter_map(imported.unqualified_values, fn(value) {
        case list.contains(host_readers, #(imported.module, value.name)) {
          True -> Ok(refusal(imported.module, value.name, imported.location))
          False -> Error(Nil)
        }
      })
    })
  let schema =
    rule.new(name: "albedo_extension_raw_store")
    |> rule.with_simple_expression_visitor(visitor: fn(expression, span) {
      case expression {
        glance.FieldAccess(_, glance.Variable(_, qualifier), function) ->
          case list.key_find(qualifiers, qualifier) {
            Ok(path) ->
              case list.contains(host_readers, #(path, function)) {
                True -> [refusal(path, function, span)]
                False -> []
              }
            Error(Nil) -> []
          }
        _ -> []
      }
    })
  list.append(unqualified, rule.visit_module(module:, schema:, source:).0)
}

fn forged(function: String, location: glance.Span) -> rule.RuleError {
  case function {
    "owned_by" ->
      rule.error(
        message: "storage.owned_by declares a feature owner outside a public feature module",
        details: "Only a public feature module (robot-docs/extensions.md) declares its owner. Declare the feature you call with extension.FeaturePlugin(feature.owner()).",
        location:,
      )
    "ledger" ->
      rule.error(
        message: "storage.ledger gives an extension the shared store",
        details: "Pass the storage.Storage handle itself: SDK and core operations take it, and the ones capability.functions lists check its declared capabilities.",
        location:,
      )
    "declare" ->
      rule.error(
        message: "storage.declare sets a handle's capabilities outside the host",
        details: "Declare capabilities in the extension's `uses`; the host records them in the handle it passes.",
        location:,
      )
    "bind" ->
      rule.error(
        message: "storage.bind binds a handle to a session outside the host",
        details: "Use the handle the host passes in your context: one that carries a session is already bound to it.",
        location:,
      )
    _ ->
      rule.error(
        message: "storage."
          <> function
          <> " builds a storage handle outside the host",
        details: "Use the storage.Storage handle the host passes in your context; it is scoped to your extension's declared tables.",
        location:,
      )
  }
}
