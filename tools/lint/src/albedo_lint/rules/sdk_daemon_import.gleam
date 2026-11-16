//// The SDK is the layer extensions build on, so it depends on nothing in the
//// daemon: no Gleam import from `albedo/daemon/` and no binding to an Erlang
//// module that lives there. The daemon reaches the SDK, not the reverse.

import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/list
import gleam/string
import glinter/rule

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_sdk_daemon_import",
    default_severity: rule.Warning,
    run: fn(module, source) {
      index.paths_of(index, source)
      |> list.filter(fn(path) {
        case layout.module_of(path) {
          Ok(module) -> layout.within(module, "albedo/harness/sdk/")
          Error(Nil) -> False
        }
      })
      |> list.flat_map(fn(_) {
        let checked =
          rule.new(name: "albedo_sdk_daemon_import")
          |> rule.with_simple_function_visitor(visitor: fn(definition, span) {
            list.filter_map(definition.attributes, fn(attribute) {
              case attribute {
                glance.Attribute(
                  "external",
                  [glance.Variable(_, "erlang"), glance.String(_, native), _],
                ) ->
                  case index.is_daemon_native(index, native) {
                    True ->
                      Ok(rule.error(
                        message: native
                          <> " is a daemon Erlang module bound from the SDK",
                        details: "Move the native into the SDK, or have the host supply the behavior through a context callback.",
                        location: span,
                      ))
                    False -> Error(Nil)
                  }
                _ -> Error(Nil)
              }
            })
          })
          |> rule.with_simple_import_visitor(visitor: fn(definition) {
            let imported = definition.definition.module
            case string.starts_with(imported, "albedo/daemon/") {
              False -> []
              True -> [
                rule.error(
                  message: imported <> " is a daemon module imported by the SDK",
                  details: "Move what the SDK needs into the SDK so the daemon imports it, or have the host supply the behavior through a context callback.",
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
