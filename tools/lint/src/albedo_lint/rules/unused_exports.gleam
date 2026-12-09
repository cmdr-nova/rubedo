//// Fast, index-backed dead-export check for `pub fn` and `pub const` across
//// first-party `src/` modules (`apps/*/src/`, `packages/*/src/`,
//// `extensions/*/src/`, and `tools/*/src/`).
////
//// Cross-module references are precomputed once in `albedo_lint/index` and
//// stored in `persistent_term`, so this rule closure captures only the opaque
//// `Index` handle and checks each module in O(exports).

import albedo_lint/capability_table
import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/bool
import gleam/list
import gleam/result
import gleam/string
import glinter/rule

const name = "albedo_unused_exports"

/// Constants in `albedo_sdk/capability` parsed directly from source by
/// `albedo_lint/capability_table`.
const capability_metadata_constants = [
  "fields", "functions", "session_functions",
]

pub fn rule(index: Index) -> rule.Rule {
  rule_with_severity(index, rule.Warning)
}

pub fn rule_with_severity(
  index: Index,
  default_severity: rule.Severity,
) -> rule.Rule {
  rule.module_rule_from_fn(name:, default_severity:, run: fn(module, source) {
    let modules =
      index.paths_of(index, source)
      |> list.filter_map(layout.any_source_module_of)
      |> list.unique
      |> list.filter(fn(module_path) { !is_exempt_module(module_path) })
    use <- bool.guard(modules == [], [])
    list.append(
      unused_functions(index, modules, module.functions),
      unused_constants(index, modules, module.constants),
    )
  })
}

fn unused_functions(
  index: Index,
  modules: List(String),
  functions: List(glance.Definition(glance.Function)),
) -> List(rule.RuleError) {
  list.filter_map(functions, fn(definition) {
    let function = definition.definition
    use <- bool.guard(function.publicity != glance.Public, Error(Nil))
    use <- bool.guard(function.name == "main", Error(Nil))
    let is_unused =
      list.any(modules, fn(module_path) {
        !index.is_export_referenced(index, module_path, function.name)
      })
    use <- bool.guard(!is_unused, Error(Nil))
    Ok(rule.error(
      message: "Public function '"
        <> function.name
        <> "' is never used by another module",
      details: "Make it private (`fn "
        <> function.name
        <> "`) if it is only used within this module, or remove it if it is dead code.",
      location: function.location,
    ))
  })
}

fn unused_constants(
  index: Index,
  modules: List(String),
  constants: List(glance.Definition(glance.Constant)),
) -> List(rule.RuleError) {
  list.filter_map(constants, fn(definition) {
    let constant = definition.definition
    use <- bool.guard(constant.publicity != glance.Public, Error(Nil))
    let is_unused =
      list.any(modules, fn(module_path) {
        !is_exempt_constant(module_path, constant.name)
        && !index.is_export_referenced(index, module_path, constant.name)
      })
    use <- bool.guard(!is_unused, Error(Nil))
    Ok(rule.error(
      message: "Public constant '"
        <> constant.name
        <> "' is never used by another module",
      details: "Make it private (`const "
        <> constant.name
        <> "`) if it is only used within this module, or remove it if it is dead code.",
      location: constant.location,
    ))
  })
}

fn is_exempt_module(module_path: String) -> Bool {
  string.contains(module_path, "/generated/")
}

fn is_exempt_constant(module_path: String, constant_name: String) -> Bool {
  let is_extension_tables =
    constant_name == "tables"
    && {
      result.is_ok(layout.extension_of_module(module_path))
      || result.is_ok(layout.library_of_module(module_path))
    }
  let is_capability_metadata =
    module_path == capability_table.capability_module
    && list.contains(capability_metadata_constants, constant_name)
  is_extension_tables || is_capability_metadata
}
