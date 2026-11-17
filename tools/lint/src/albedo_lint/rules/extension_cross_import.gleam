//// An extension imports no other extension's modules. Code several
//// extensions share lives in a shared library (`layout.libraries`), a
//// workspace package any extension may import, and a feature that depends on
//// another extension's behaviour reaches it through a plugin contract in the
//// active composition (robot-docs/extensions.md, "Shared extension
//// libraries"). Once every extension is its own package, the compiler and
//// `test/packages.sh check` refuse such an import, and this rule goes.

import albedo_lint/index.{type Index}
import albedo_lint/layout
import gleam/list
import gleam/result
import glinter/rule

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
            case result.is_ok(owner) && owner != Ok(extension) {
              False -> []
              True -> [
                rule.error(
                  message: imported <> " crosses the extension import boundary",
                  details: "Move code several extensions share into a shared library package, or reach the other extension through a plugin contract in the active composition.",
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
