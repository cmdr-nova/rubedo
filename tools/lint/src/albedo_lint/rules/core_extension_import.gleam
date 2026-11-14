//// Core reaches extensions through plugin contracts, not extension modules.

import albedo_lint/index.{type Index}
import glance
import gleam/dict
import gleam/list
import gleam/string
import glinter/rule

/// The registry installs every extension, so it imports their declarations.
const registry = "src/albedo/harness/extensions.gleam"

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_core_extension_import",
    default_severity: rule.Warning,
    run: fn(module, source) {
      index.paths_of(index, source)
      |> list.filter(is_core)
      |> list.flat_map(fn(_) {
        let checked =
          rule.new(name: "albedo_core_extension_import")
          |> rule.with_simple_function_visitor(visitor: fn(definition, span) {
            list.filter_map(definition.attributes, fn(attribute) {
              case attribute {
                glance.Attribute(
                  "external",
                  [glance.Variable(_, "erlang"), glance.String(_, native), _],
                ) ->
                  case dict.get(index.native_owners, native) {
                    Ok(owner) ->
                      Ok(rule.error(
                        message: native
                          <> " is an Erlang module owned by the "
                          <> owner
                          <> " extension, bound from core",
                        details: "Reach extension behavior through a plugin contract in the active composition, or move the native into a core module.",
                        location: span,
                      ))
                    Error(_) -> Error(Nil)
                  }
                _ -> Error(Nil)
              }
            })
          })
          |> rule.with_simple_import_visitor(visitor: fn(definition) {
            let imported = definition.definition.module
            case string.starts_with(imported, "albedo/harness/extensions/") {
              False -> []
              True -> [
                rule.error(
                  message: imported
                    <> " is an extension module imported from core",
                  details: "Reach extension behavior through a plugin contract in the active composition, or move shared code into a core module. Only the extension registry may import extension modules.",
                  location: definition.definition.location,
                ),
              ]
            }
          })
        rule.visit_module(module:, schema: checked, source:).0
      })
      |> list.unique
    },
  )
}

/// Daemon, harness, and SDK modules outside extension directories.
fn is_core(path: String) -> Bool {
  string.starts_with(path, "src/albedo/")
  && !string.starts_with(path, "src/albedo/harness/extensions/")
  && path != registry
}
