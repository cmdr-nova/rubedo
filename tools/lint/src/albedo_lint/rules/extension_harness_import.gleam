//// Extension imports stay within the documented SDK boundary.

import albedo_lint/index.{type Index}
import gleam/list
import gleam/string
import glinter/rule

const allowed = [
  "albedo/harness/context_limits",
  "albedo/harness/links",
  "albedo/harness/location",
  "albedo/harness/ssh",
  "albedo/harness/worktree",
  "albedo/harness/compaction",
  "albedo/harness/cache_ttl",
  "albedo/harness/capabilities",
  "albedo/harness/project_files",
  "albedo/harness/instruction_files",
  "albedo/harness/extension/selection",
  "albedo/harness/kernel/jobs",
  "albedo/harness/kernel/resources",
]

// Core-owned domains whose submodules are all available to extensions.
const allowed_prefixes = ["albedo/harness/skills/"]

// Kernel modules only the named extension may import. The python extension
// drives cells through them. Link, launch, recovery, termination, and storage
// modules stay private to core.
const owned = [
  #("python", "albedo/harness/kernel"),
  #("python", "albedo/harness/kernel/journal"),
  #("python", "albedo/harness/kernel/tool"),
]

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_extension_harness_import",
    default_severity: rule.Warning,
    run: fn(module, source) {
      index.extensions_of(index, source)
      |> list.flat_map(fn(extension) {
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
              && !list.contains(owned, #(extension, imported))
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
