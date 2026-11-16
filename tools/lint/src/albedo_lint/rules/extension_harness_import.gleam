//// Extension imports stay within the documented SDK boundary.

import albedo_lint/index.{type Index}
import gleam/list
import gleam/string
import glinter/rule

// No kernel module is open to extensions. The kernel itself, its journal, job
// book and recorded processes, the python tool and the harness base
// (`kernel/base`) are core's: every session composes them, so no extension
// drives cells. Extensions take the kernel's types from `sdk/kernel` and read
// its job book and processes through the `kernel_jobs` and `kernel_resources`
// capabilities, and the saved selection through `selection`.
const allowed = [
  "albedo/harness/context_limits",
  "albedo/harness/links",
  "albedo/harness/location",
  "albedo/harness/ssh",
  "albedo/harness/worktree",
  "albedo/harness/compaction",
  "albedo/harness/size",
  "albedo/harness/cache_ttl",
  "albedo/harness/capabilities",
  "albedo/harness/project_files",
  "albedo/harness/instruction_files",
]

// Core-owned domains whose submodules are all available to extensions.
const allowed_prefixes = ["albedo/harness/skills/"]

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_extension_harness_import",
    default_severity: rule.Warning,
    run: fn(module, source) {
      index.extensions_of(index, source)
      |> list.flat_map(fn(_) {
        let checked =
          rule.new(name: "albedo_extension_harness_import")
          |> rule.with_simple_import_visitor(visitor: fn(definition) {
            let imported = definition.definition.module
            case
              string.starts_with(imported, "albedo/harness/")
              && !string.starts_with(imported, "albedo/harness/sdk/")
              && !string.starts_with(imported, "albedo/harness/extensions/")
              && !list.contains(allowed, imported)
              && !list.any(allowed_prefixes, string.starts_with(imported, _))
            {
              False -> []
              True -> [
                rule.error(
                  message: imported <> " crosses the extension import boundary",
                  details: "Use albedo/harness/sdk helpers or an allow-listed harness domain module instead of host implementation modules.",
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
