//// SDK and extension modules do not reach process-wide registrations, such as
//// registered names, `global`, persistent terms, named tables, application
//// environment, or `albedo_process/registry`, except for the reviewed uses in
//// `albedo_lint/registrations`. This rule reads Gleam bindings and the
//// gleam_erlang and gleam_otp naming APIs. A binding cannot show its
//// arguments, so every binding to `ets:new` or to an OTP start that accepts a
//// name counts. The Erlang source check covers `.erl` files.

import albedo_lint/index.{type Index}
import albedo_lint/registrations
import glance
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import glinter/rule

const name = "albedo_process_registration"

const details =
  "Pass a capability or handle in the context instead of finding behavior through a process-wide registration. Caches, single-flight claims, subscriptions, locks, and handle names may be added to the reviewed allow-list in tools/lint/src/albedo_lint/registrations.gleam."

pub fn rule(index: Index) -> rule.Rule {
  rule_with(index, registrations.entries())
}

/// The rule with a given allow-list, for tests.
pub fn rule_with(
  index: Index,
  entries: List(registrations.Allowed),
) -> rule.Rule {
  rule.module_rule_from_fn(
    name:,
    default_severity: rule.Warning,
    run: fn(module, source) {
      let aliases = aliases(module)
      index.paths_of(index, source)
      |> list.filter(registrations.in_scope)
      |> list.flat_map(fn(path) {
        let flagged = fn(target) {
          !registrations.allowed(entries, path, target)
        }
        let checked =
          rule.new(name:)
          |> rule.with_simple_function_visitor(visitor: fn(definition, span) {
            list.filter_map(definition.attributes, fn(attribute) {
              case attribute {
                glance.Attribute(
                  "external",
                  [
                    glance.Variable(_, "erlang"),
                    glance.String(_, native),
                    glance.String(_, function),
                  ],
                ) -> {
                  let target = native <> ":" <> function
                  case
                    {
                      registrations.erlang_facility(native, function)
                      || registrations.erlang_named_start(native, function)
                    }
                    && flagged(target)
                  {
                    True -> Ok(finding(target, span))
                    False -> Error(Nil)
                  }
                }
                _ -> Error(Nil)
              }
            })
          })
          |> rule.with_simple_import_visitor(visitor: fn(definition) {
            let imported = definition.definition
            list.filter_map(imported.unqualified_values, fn(value) {
              let target = imported.module <> "." <> value.name
              case
                registrations.gleam_facility(imported.module, value.name)
                && flagged(target)
              {
                True -> Ok(finding(target, imported.location))
                False -> Error(Nil)
              }
            })
          })
          |> rule.with_simple_expression_visitor(visitor: fn(expression, span) {
            case expression {
              glance.FieldAccess(_, glance.Variable(_, local), label) ->
                case list.key_find(aliases, local) {
                  Ok(module) -> {
                    let target = module <> "." <> label
                    case
                      registrations.gleam_facility(module, label)
                      && flagged(target)
                    {
                      True -> [finding(target, span)]
                      False -> []
                    }
                  }
                  Error(_) -> []
                }
              _ -> []
            }
          })
        rule.visit_module(module:, schema: checked, source:).0
      })
      |> list.unique
    },
  )
}

fn finding(target: String, location: glance.Span) -> rule.RuleError {
  rule.error(
    message: target <> " reaches a process-wide registration",
    details:,
    location:,
  )
}

/// Each imported module's local name, such as `process` for
/// `gleam/erlang/process`.
fn aliases(module: glance.Module) -> List(#(String, String)) {
  list.filter_map(module.imports, fn(definition) {
    let imported = definition.definition
    case imported.alias {
      Some(glance.Named(alias)) -> Ok(#(alias, imported.module))
      Some(glance.Discarded(_)) -> Error(Nil)
      None ->
        case string.split(imported.module, "/") |> list.last {
          Ok(last) -> Ok(#(last, imported.module))
          Error(_) -> Error(Nil)
        }
    }
  })
}
