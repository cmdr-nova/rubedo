//// An extension reads a host capability from its contexts only when its
//// directory declares it in a `pub const uses` list
//// (robot-docs/extensions.md, "Extension capabilities"). The host denies an
//// undeclared capability at run time; this rule finds the read before it
//// fails. It also flags a declared capability no module in the directory
//// reads, a name that is not a capability, and a `uses:` argument written
//// as a non-empty list rather than the declared constant.

import albedo_lint/capabilities
import albedo_lint/index.{type Index}
import glance
import gleam/list
import gleam/string
import glinter/rule

const name = "albedo_extension_capability"

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name:,
    default_severity: rule.Warning,
    run: fn(module, source) {
      index.paths_of(index, source)
      |> list.filter(string.starts_with(_, "src/"))
      |> list.flat_map(fn(path) {
        case index.extension_of(path) {
          Ok(extension) -> check(index, extension, module, source)
          Error(Nil) -> []
        }
      })
      |> list.unique
    },
  )
}

fn check(
  index: Index,
  extension: String,
  module: glance.Module,
  source: String,
) -> List(rule.RuleError) {
  let declared = index.uses_by(index, extension)
  let used = index.used_by(index, extension)
  let undeclared =
    capabilities.reads(module)
    |> list.filter(fn(read) { !list.contains(declared, read.capability) })
    |> list.map(fn(read) {
      rule.error(
        message: read.context
          <> "."
          <> read.field
          <> " is the "
          <> read.capability
          <> " capability, which the "
          <> extension
          <> " extension does not declare",
        details: "Add capability."
          <> read.capability
          <> " to the extension's `pub const uses`; the host denies a capability an extension does not declare.",
        location: read.location,
      )
    })
  let declarations =
    capabilities.declared(module, "uses")
    |> list.filter_map(fn(entry) {
      let #(capability, location) = entry
      case
        list.contains(capabilities.names, capability),
        list.contains(used, capability)
      {
        False, _ ->
          Ok(rule.error(
            message: capability <> " is not a host capability",
            details: "Name a constructor of albedo/harness/sdk/capability.Capability.",
            location:,
          ))
        True, False ->
          Ok(rule.error(
            message: "the "
              <> extension
              <> " extension declares "
              <> capability
              <> " but never reads it",
            details: "Remove it from `pub const uses`, so the host denies what the extension does not need.",
            location:,
          ))
        True, True -> Error(Nil)
      }
    })
  list.flatten([undeclared, declarations, inline(module, source)])
}

/// `uses:` arguments written as a non-empty list: the lint reads only the
/// `pub const uses` declaration, so an inline list would escape it.
fn inline(module: glance.Module, source: String) -> List(rule.RuleError) {
  let schema =
    rule.new(name:)
    |> rule.with_simple_expression_visitor(visitor: fn(expression, _) {
      case expression {
        glance.Call(_, _, arguments) ->
          list.filter_map(arguments, fn(argument) {
            case argument {
              glance.LabelledField(
                label: "uses",
                item: glance.List(location, [_, ..], _),
                ..,
              ) ->
                Ok(rule.error(
                  message: "uses is written inline",
                  details: "Declare the capabilities in a `pub const uses` in the extension's directory and pass that constant.",
                  location:,
                ))
              _ -> Error(Nil)
            }
          })
        _ -> []
      }
    })
  rule.visit_module(module:, schema:, source:).0
}
