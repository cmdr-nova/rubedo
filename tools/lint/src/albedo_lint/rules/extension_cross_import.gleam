//// Extension imports stay within the documented SDK boundary.

import albedo_lint/index.{type Index}
import albedo_lint/layout
import gleam/list
import gleam/result
import glinter/rule

// Supported feature APIs. These expose deliberate dependencies, not arbitrary
// access to another extension's declaration, worker, or private storage module.
pub const public_modules = [
  "albedo/harness/extensions/models/catalogue",
  "albedo/harness/extensions/lcm/core",
  "albedo/harness/extensions/lcm/graph",
  "albedo/harness/extensions/rolling/strategy",
  "albedo/harness/extensions/memory/linked",
]

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_extension_cross_import",
    default_severity: rule.Warning,
    run: fn(module, source) {
      index.extensions_of(index, source)
      |> list.flat_map(fn(extension) {
        let checked =
          rule.new(name: "albedo_extension_cross_import")
          |> rule.with_simple_import_visitor(visitor: fn(definition) {
            let imported = definition.definition.module
            let owner = layout.extension_of_module(imported)
            case
              result.is_ok(owner)
              && !list.contains(public_modules, imported)
              && owner != Ok(extension)
            {
              False -> []
              True -> [
                rule.error(
                  message: imported <> " crosses the extension import boundary",
                  details: "Use an SDK contract, an explicit public feature API, or a provider from the active composition instead of another extension's private modules.",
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
