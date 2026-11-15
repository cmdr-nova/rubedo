//// Extensions reach the daemon's store through their own `sdk/storage`
//// handle, not the shared `sdk/store` (robot-docs/extensions.md). Only the
//// host builds a handle, so `storage.new` is refused in extension code.
//// `storage_baseline.raw_store_imports` lists the modules that imported
//// `sdk/store` before the handle existed, and it may only shrink.

import albedo_lint/index.{type Index}
import albedo_lint/storage_baseline
import glance
import gleam/list
import gleam/option.{None, Some}
import glinter/rule

const store = "albedo/harness/sdk/store"

const storage = "albedo/harness/sdk/storage"

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_extension_raw_store",
    default_severity: rule.Warning,
    run: fn(module, source) {
      let all = index.paths_of(index, source)
      let paths =
        list.filter(all, fn(path) { index.extension_of(path) |> is_ok })
      let missing = case list.contains(all, index.baseline_anchor) {
        True -> missing_baseline(index)
        False -> []
      }
      case paths {
        [] -> missing
        _ -> {
          let imports = raw_imports(module)
          let baselined =
            list.filter(paths, list.contains(
              storage_baseline.raw_store_imports,
              _,
            ))
          let unlisted = list.length(baselined) < list.length(paths)
          let new = case unlisted {
            True ->
              list.map(imports, fn(location) {
                rule.error(
                  message: store <> " gives an extension the shared store",
                  details: "Use the storage.Storage handle in your context and the albedo/harness/sdk/storage operations.",
                  location:,
                )
              })
            False -> []
          }
          let stale = case imports, baselined {
            [], [_, ..] -> [
              rule.error(
                message: "the storage baseline still lists this module",
                details: "Delete its path from raw_store_imports in tools/lint/src/albedo_lint/storage_baseline.gleam; the baseline only shrinks.",
                location: glance.Span(0, 0),
              ),
            ]
            _, _ -> []
          }
          list.flatten([new, stale, constructions(module, source), missing])
        }
      }
    },
  )
}

/// Baseline entries for paths the index no longer has, which no module
/// check can see. They are reported once, on `sdk/storage`.
fn missing_baseline(index: Index) -> List(rule.RuleError) {
  storage_baseline.raw_store_imports
  |> list.filter(fn(listed) { !index.has_path(index, listed) })
  |> list.map(fn(listed) {
    rule.error(
      message: "the storage baseline lists "
        <> listed
        <> ", which does not exist",
      details: "Delete its path from raw_store_imports in tools/lint/src/albedo_lint/storage_baseline.gleam; the baseline only shrinks.",
      location: glance.Span(0, 0),
    )
  })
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

/// Every use of `storage.new`, qualified under any alias or imported
/// unqualified.
fn constructions(
  module: glance.Module,
  source: String,
) -> List(rule.RuleError) {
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
            case value.name {
              "new" -> Ok(imported.location)
              _ -> Error(Nil)
            }
          })
        False -> []
      }
    })
  let schema =
    rule.new(name: "albedo_extension_raw_store")
    |> rule.with_simple_expression_visitor(visitor: fn(expression, span) {
      case expression {
        glance.FieldAccess(_, glance.Variable(_, qualifier), "new") ->
          case list.contains(qualifiers, qualifier) {
            True -> [forged(span)]
            False -> []
          }
        _ -> []
      }
    })
  list.append(
    list.map(unqualified, forged),
    rule.visit_module(module:, schema:, source:).0,
  )
}

fn forged(location: glance.Span) -> rule.RuleError {
  rule.error(
    message: "storage.new builds a storage handle outside the host",
    details: "Use the storage.Storage handle the host passes in your context; it is scoped to your extension's declared tables.",
    location:,
  )
}
