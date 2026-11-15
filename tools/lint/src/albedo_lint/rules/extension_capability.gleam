//// An extension reads a host capability from its contexts only when its
//// directory declares it in a `pub const uses` list
//// (robot-docs/extensions.md, "Extension capabilities"). The host denies an
//// undeclared capability at run time; this rule finds the read before it
//// fails. A call of an SDK function that grants a capability to a caller
//// holding only a store counts as a read too. It also flags a declared
//// capability no module in the directory reads, a name that is not a
//// capability, and a `uses:` argument that is not the directory's `uses`
//// constant, or `[]` in a directory without one.

import albedo_lint/capabilities
import albedo_lint/index.{type Index}
import glance
import gleam/list
import gleam/option.{None}
import gleam/result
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
    capabilities.reads(module, index.capabilities)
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
        list.contains(index.capabilities.names, capability),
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
  list.flatten([
    undeclared,
    declarations,
    passed(module, source, index.declares_uses(index, extension)),
  ])
}

/// `uses:` arguments other than the directory's declaration: a reference
/// to its `uses` constant when the directory has one, and `[]` when it has
/// none. The lint reads only the constant, so anything else could hand the
/// host a list the lint never checked.
fn passed(
  module: glance.Module,
  source: String,
  declared: Bool,
) -> List(rule.RuleError) {
  let schema =
    rule.new(name:)
    |> rule.with_simple_expression_visitor(visitor: fn(expression, span) {
      case expression {
        glance.Call(_, _, arguments) ->
          list.filter_map(arguments, fn(argument) {
            let found = case argument {
              glance.ShorthandField(label: "uses", location:) ->
                Ok(#(True, False, location))
              glance.LabelledField(label: "uses", item:, ..) ->
                case item {
                  glance.Variable(location, "uses") ->
                    Ok(#(True, False, location))
                  glance.FieldAccess(location, glance.Variable(..), "uses") ->
                    Ok(#(True, False, location))
                  glance.List(location, [], None) ->
                    Ok(#(False, True, location))
                  _ -> Ok(#(False, False, span))
                }
              _ -> Error(Nil)
            }
            use #(constant, empty, location) <- result.try(found)
            case declared, constant, empty {
              True, True, _ -> Error(Nil)
              False, _, True -> Error(Nil)
              True, _, _ ->
                Ok(rule.error(
                  message: "uses is not the directory's `uses` constant",
                  details: "Pass the `pub const uses` the extension's directory declares; extensions in one directory share it.",
                  location:,
                ))
              False, _, _ ->
                Ok(rule.error(
                  message: "uses is not [] in a directory with no `pub const uses`",
                  details: "Declare the capabilities in a `pub const uses` in the extension's directory and pass that constant, or pass [].",
                  location:,
                ))
            }
          })
        _ -> []
      }
    })
  rule.visit_module(module:, schema:, source:).0
}
