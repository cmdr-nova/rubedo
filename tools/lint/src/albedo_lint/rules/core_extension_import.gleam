//// Core reaches extensions through plugin contracts, not extension modules.
////
//// Every extension is a workspace package, `albedo_ext_<dir>`, and albedo's
//// own `src/` is core. Albedo depends on every extension package, so the
//// compiler accepts any import of their modules from core. This rule keeps
//// the one the design needs: the extension registry imports each extension's
//// top module, `albedo_ext_<dir>`, and nothing else in core imports an
//// extension module or binds an Erlang module an extension owns. A package
//// cannot import an extension at all: it would have to declare the
//// extension package, which `test/packages.sh check` refuses.

import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/list
import gleam/result
import glinter/rule

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_core_extension_import",
    default_severity: rule.Warning,
    run: fn(module, source) {
      index.paths_of(index, source)
      |> list.filter(is_core)
      |> list.flat_map(fn(path) {
        let registry = layout.is_registry(path)
        let checked =
          rule.new(name: "albedo_core_extension_import")
          |> rule.with_simple_function_visitor(visitor: fn(definition, span) {
            list.filter_map(definition.attributes, fn(attribute) {
              case attribute {
                glance.Attribute(
                  "external",
                  [glance.Variable(_, "erlang"), glance.String(_, native), _],
                ) ->
                  case index.native_owner(index, native) {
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
            case
              result.is_ok(layout.extension_of_module(imported)),
              registry && layout.is_extension_top(imported)
            {
              False, _ | True, True -> []
              True, False -> [
                rule.error(
                  message: imported
                    <> " is an extension module imported from core",
                  details: "Reach extension behavior through a plugin contract in the active composition, or move shared code into a core module or a shared library. Only the extension registry imports extensions, and only their top modules, albedo_ext_<dir>.",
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

/// A source in albedo's own `src/`, the registry included. A workspace
/// package is never core: the SDK, the libraries and the extensions are
/// packages, which declare what they import.
fn is_core(path: String) -> Bool {
  layout.is_source(path)
  && {
    case layout.package_of(path) {
      Error(Nil) | Ok(#("apps/albedo", "albedo")) -> True
      _ -> False
    }
  }
}
