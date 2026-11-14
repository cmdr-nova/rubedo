//// Core reaches extensions through plugin contracts, not extension modules.

import albedo_lint/index.{type Index}
import glance
import gleam/dict
import gleam/list
import gleam/string
import glinter/rule

/// The registry installs every extension, so it imports their declarations.
const registry = "src/albedo/harness/extensions.gleam"

// Core imports of extension modules that predate this rule. Remove a pair when
// its import moves behind a plugin contract or into a core module. Do not add
// pairs: a new core need goes through a contract in the active composition.
const baseline = [
  #(
    "src/albedo/daemon/http_acp.gleam",
    "albedo/harness/extensions/mcp/extension",
  ),
  #("src/albedo/daemon/history.gleam", "albedo/harness/extensions/lcm/graph"),
  #(
    "src/albedo/daemon/quota.gleam",
    "albedo/harness/extensions/antigravity/accounts",
  ),
  #(
    "src/albedo/daemon/quota.gleam",
    "albedo/harness/extensions/claude/accounts",
  ),
  #("src/albedo/daemon/quota.gleam", "albedo/harness/extensions/codex/accounts"),
  #(
    "src/albedo/daemon/quota.gleam",
    "albedo/harness/extensions/openai/extension",
  ),
  #(
    "src/albedo/daemon/quota.gleam",
    "albedo/harness/extensions/opencode_go/accounts",
  ),
  #(
    "src/albedo/daemon/registry.gleam",
    "albedo/harness/extensions/schedule/ledger",
  ),
  #(
    "src/albedo/daemon/session_configure.gleam",
    "albedo/harness/extensions/bedrock/converse_wire",
  ),
  #(
    "src/albedo/harness/runtime.gleam",
    "albedo/harness/extensions/bedrock/reasoning",
  ),
  #(
    "src/albedo/harness/worktree.gleam",
    "albedo/harness/extensions/work/ledger",
  ),
]

// Core Gleam bindings to extension-owned Erlang modules that predate this rule.
// The same shrink-only policy applies. Core Erlang modules that call extension
// natives directly are outside this rule; robot-docs/extensions.md lists them.
const native_baseline = [
  #("src/albedo/daemon/quota.gleam", "albedo_antigravity"),
]

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_core_extension_import",
    default_severity: rule.Warning,
    run: fn(module, source) {
      index.paths_of(index, source)
      |> list.filter(is_core)
      |> list.flat_map(fn(path) {
        let checked =
          rule.new(name: "albedo_core_extension_import")
          |> rule.with_simple_function_visitor(visitor: fn(definition, span) {
            list.filter_map(definition.attributes, fn(attribute) {
              case attribute {
                glance.Attribute(
                  "external",
                  [glance.Variable(_, "erlang"), glance.String(_, native), _],
                ) ->
                  case dict.get(index.native_owners, native) {
                    Ok(owner) ->
                      case list.contains(native_baseline, #(path, native)) {
                        True -> Error(Nil)
                        False ->
                          Ok(rule.error(
                            message: native
                              <> " is an Erlang module owned by the "
                              <> owner
                              <> " extension, bound from core",
                            details: "Reach extension behavior through a plugin contract in the active composition, or move the native into a core module.",
                            location: span,
                          ))
                      }
                    Error(_) -> Error(Nil)
                  }
                _ -> Error(Nil)
              }
            })
          })
          |> rule.with_simple_import_visitor(visitor: fn(definition) {
            let imported = definition.definition.module
            case
              string.starts_with(imported, "albedo/harness/extensions/")
              && !list.contains(baseline, #(path, imported))
            {
              False -> []
              True -> [
                rule.error(
                  message: imported
                    <> " is an extension module imported from core",
                  details: "Reach extension behavior through a plugin contract in the active composition, or move shared code into a core module. Only the extension registry and the baseline in core_extension_import may import extension modules.",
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

/// Daemon, harness, and SDK modules outside extension directories.
fn is_core(path: String) -> Bool {
  string.starts_with(path, "src/albedo/")
  && !string.starts_with(path, "src/albedo/harness/extensions/")
  && path != registry
}
