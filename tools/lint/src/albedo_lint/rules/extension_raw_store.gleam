//// Extensions reach the daemon's store through their own `sdk/storage`
//// handle, not the shared `sdk/store` (robot-docs/extensions.md). Only the
//// host builds or grants a handle, so `storage.new` and `storage.grant` are
//// refused in extension code, and only a public feature module declares its
//// owner with `storage.owned_by`.

import albedo_lint/index.{type Index}
import albedo_lint/rules/extension_cross_import
import glance
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import glinter/rule

const store = "albedo/harness/sdk/store"

const storage = "albedo/harness/sdk/storage"

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_extension_raw_store",
    default_severity: rule.Warning,
    run: fn(module, source) {
      let paths =
        index.paths_of(index, source)
        |> list.filter(fn(path) { index.extension_of(path) |> is_ok })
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
          list.append(imports, constructions(module, source, public))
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
/// alias or imported unqualified: `new` and `grant` everywhere, and
/// `owned_by` outside a public feature module.
fn constructions(
  module: glance.Module,
  source: String,
  public: Bool,
) -> List(rule.RuleError) {
  let refused = case public {
    True -> ["new", "grant"]
    False -> ["new", "grant", "owned_by"]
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

fn forged(function: String, location: glance.Span) -> rule.RuleError {
  case function {
    "owned_by" ->
      rule.error(
        message: "storage.owned_by declares a feature owner outside a public feature module",
        details: "Only a public feature module (robot-docs/extensions.md) declares its owner. Declare the feature you call with extension.FeaturePlugin(feature.owner()).",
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
