//// First-party source modules (`apps/*/src`, `packages/*/src`, and
//// `extensions/*/src`) do not declare `@external(erlang, "gleam_stdlib",
//// "identity")` unchecked casts outside the reviewed
//// `#(module, function, signature)` allow-list in `reviewed`
//// (robot-docs/gleam-lint.md, "Unchecked cast rule"). Prefer
//// `albedo_bytes/term.to_dynamic` for upcasts, `gleam/dynamic/decode` for
//// decoding, `albedo_process.decode_pid` / `albedo_process.pid_decoder` for
//// Erlang pids, and `albedo_bytes.utf8` / `albedo_bytes.utf8_lossy` for UTF-8
//// text.

import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import glinter/rule

const name = "albedo_unchecked_cast"

const details =
  "Use albedo_bytes/term.to_dynamic for upcasts, gleam/dynamic/decode for decoding, albedo_process.decode_pid for pids, or albedo_bytes.utf8 / albedo_bytes.utf8_lossy for text. Add genuinely unavoidable FFI coercions to reviewed in tools/lint/src/albedo_lint/rules/unchecked_cast.gleam with their exact type signature and a one-line reason."

/// One reviewed `@external(erlang, "gleam_stdlib", "identity")` binding,
/// scoped to a single `#(module, function, signature)` tuple so an allow-listed
/// module cannot add a second unreviewed cast or silently widen a reviewed
/// cast's type signature.
pub type Allowed {
  Allowed(module: String, function: String, signature: String, why: String)
}

/// A problem found while verifying `reviewed` against indexed source modules.
pub type AllowListProblem {
  /// The allow-list entry matches no `@external(erlang, "gleam_stdlib",
  /// "identity")` declaration with the expected signature.
  StaleEntry(Allowed)
  /// A module named in `reviewed` could not be parsed by Glance.
  ParseError(path: String)
}

/// Reviewed `@external(erlang, "gleam_stdlib", "identity")` bindings across
/// `apps/*/src`, `packages/*/src`, and `extensions/*/src`.
pub const reviewed: List(Allowed) = [
  Allowed(
    "albedo/acp/acp_attachments",
    "atom_name",
    "Atom -> Name(Message)",
    "casts the fixed daemon-service atom albedo_acp_attachments to process.Name",
  ),
  Allowed(
    "albedo/commands/terminals",
    "atom_name",
    "Atom -> Name(ManagerMessage)",
    "casts the fixed daemon-service atom albedo_terminals_manager to process.Name",
  ),
  Allowed(
    "albedo/composition/extension_cache",
    "coerce",
    "Dynamic -> a",
    "unboxes the sealed-build extension config term decoded by binary_to_term",
  ),
  Allowed(
    "albedo/kernel/driver",
    "unsafe_table",
    "Dynamic -> Table",
    "casts the driver's ETS table reference read from its own process dictionary",
  ),
  Allowed(
    "albedo/lifecycle/boot_code",
    "unsafe_charlist",
    "Dynamic -> Charlist",
    "reads Charlist paths from code:where_is_file/1 and the {albedo_code, cache} persistent term",
  ),
  Allowed(
    "albedo/lifecycle/standby_handover",
    "unsafe_name",
    "Atom -> Name(a)",
    "casts the fixed daemon-service atom albedo_standby_relay to process.Name",
  ),
  Allowed(
    "albedo/runtime/admission",
    "coerce",
    "a -> b",
    "builds ETS match-spec variables and erases polymorphic worker envelope and cancel callbacks",
  ),
  Allowed(
    "albedo/runtime/measurement",
    "coerce",
    "Dynamic -> a",
    "reads typed Option(a) values stored by this module in the process dictionary",
  ),
  Allowed(
    "albedo/session/turn",
    "unsafe_coerce",
    "Dynamic -> a",
    "upgrades persisted older-arity submission tuples to the current Gleam record shape",
  ),
  Allowed(
    "albedo/storage/active_output_store",
    "unsafe_text",
    "BitArray -> String",
    "passes raw pread slices that may start on a UTF-8 continuation byte to http_api.content_slice",
  ),
  Allowed(
    "albedo/workspace/ssh",
    "server_name",
    "Atom -> Name(Message)",
    "casts the fixed cache-actor atom albedo_ssh to process.Name",
  ),
  Allowed(
    "albedo_bytes",
    "unchecked_text",
    "BitArray -> String",
    "post-validation zero-copy UTF-8 cast after unicode:characters_to_binary",
  ),
  Allowed(
    "albedo_bytes/term",
    "to_dynamic",
    "a -> Dynamic",
    "canonical upcast boxing Gleam terms as Dynamic for Erlang interop",
  ),
  Allowed(
    "albedo_bytes/term_codec",
    "unsafe_binary",
    "Dynamic -> BitArray",
    "post-erlang:is_binary whole-byte binary cast",
  ),
  Allowed(
    "albedo_bytes/text",
    "as_text",
    "BitArray -> String",
    "post-validation zero-copy UTF-8 cast after unicode:characters_to_binary",
  ),
  Allowed(
    "albedo_http",
    "coerce",
    "a -> b",
    "Erlang socket, option, and result term interop with albedo_http/connect and ssl",
  ),
  Allowed(
    "albedo_http/body",
    "coerce",
    "a -> b",
    "embeds deferred, digest, and compressed body records inside StringTree iodata",
  ),
  Allowed(
    "albedo_http/buffered",
    "unchecked_text",
    "BitArray -> String",
    "passes arbitrary binary request bodies through StringTree iodata to albedo_http.open_method",
  ),
  Allowed(
    "albedo_http/connect",
    "coerce",
    "a -> b",
    "Erlang gen_tcp and ssl option proplist, socket tuple, and error term interop",
  ),
  Allowed(
    "albedo_http/pool",
    "coerce",
    "a -> b",
    "casts the fixed albedo_http_pool atom to process.Name(Message) and subject tag",
  ),
  Allowed(
    "albedo_json",
    "as_json",
    "String -> Json",
    "treats already-encoded JSON text as gleam/json.Json iodata",
  ),
  Allowed(
    "albedo_json/fields",
    "coerce",
    "a -> b",
    "zero-copy field extraction from decoded JSON maps after runtime type guards",
  ),
  Allowed(
    "albedo_model",
    "coerce",
    "a -> b",
    "embeds deferred request body parts and raw iodata pieces inside gleam/json.Json",
  ),
  Allowed(
    "albedo_oauth/listener",
    "to_dynamic",
    "a -> Dynamic",
    "boxes IPv4 4-tuple and IPv6 8-tuple addresses for gen_tcp:listen without albedo_bytes",
  ),
  Allowed(
    "albedo_openai/attestation",
    "coerce",
    "a -> b",
    "embeds a streaming request_body.digest placeholder inside gleam/json.Json iodata",
  ),
  Allowed(
    "albedo_ports/subprocess",
    "charlist_to_dynamic",
    "Charlist -> Dynamic",
    "boxes Charlist values for Erlang port env options without albedo_bytes",
  ),
  Allowed(
    "albedo_ports/subprocess",
    "unchecked_text",
    "BitArray -> String",
    "returns raw child stdout bytes as text in leaf package without albedo_bytes",
  ),
  Allowed(
    "albedo_ports/unix_socket",
    "term",
    "a -> Dynamic",
    "boxes Socket and option tuples as Dynamic for gen_tcp and inet without albedo_bytes",
  ),
  Allowed(
    "albedo_process",
    "unsafe_pid",
    "Dynamic -> Pid",
    "checked Pid cast guarded by erlang:is_pid inside decode_pid and pid_decoder",
  ),
  Allowed(
    "albedo_process/actor_call",
    "alias_address",
    "Dynamic -> Pid",
    "treats an OTP monitor([alias]) reference as a Pid for unsafely_create_subject",
  ),
  Allowed(
    "albedo_process/actor_call",
    "alias_monitor",
    "Dynamic -> Monitor",
    "treats an OTP monitor([alias]) reference as a process.Monitor for select_specific_monitor",
  ),
  Allowed(
    "albedo_process/internal/term",
    "to_dynamic",
    "a -> Dynamic",
    "package-internal upcast boxing terms as Dynamic without albedo_bytes",
  ),
  Allowed(
    "albedo_process/pinned",
    "coerce",
    "a -> b",
    "boxes and unboxes typed values stored under a module-private persistent_term key",
  ),
  Allowed(
    "albedo_sdk/accounts",
    "unsafe_coerce",
    "Dynamic -> a",
    "reads the typed account value last stored in this module's process-dictionary slot",
  ),
  Allowed(
    "albedo_sdk/image_codec",
    "coerce",
    "a -> b",
    "walks and rewrites persisted Erlang image terms (tuples, lists, maps, closures)",
  ),
  Allowed(
    "albedo_sdk/network_context",
    "unsafe_route",
    "Dynamic -> Route",
    "reads the Route value stored by this module in the process dictionary",
  ),
  Allowed(
    "albedo_sdk/peers",
    "from_dynamic",
    "Dynamic -> a",
    "unboxes a peer service value stored under its phantom-typed Key(service)",
  ),
  Allowed(
    "albedo_sdk/skills/files",
    "coerce",
    "Dynamic -> a",
    "reads the link-info memo Dict stored by this module in the process dictionary",
  ),
  Allowed(
    "aws_event_stream",
    "unchecked_text",
    "BitArray -> String",
    "post-validation zero-copy UTF-8 cast after unicode:characters_to_binary in leaf package",
  ),
]

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name:,
    default_severity: rule.Warning,
    run: fn(module, source) { check(index, reviewed, module, source) },
  )
}

/// The rule with a given allow-list, for tests.
pub fn rule_with(index: Index, entries: List(Allowed)) -> rule.Rule {
  rule.module_rule_from_fn(
    name:,
    default_severity: rule.Warning,
    run: fn(module, source) { check(index, entries, module, source) },
  )
}

/// Allow-list entries whose module is missing from `index` or no longer
/// declares a matching `@external(erlang, "gleam_stdlib", "identity")` binding
/// with the reviewed signature, plus parse errors on allow-listed files.
pub fn stale_entries(
  index: Index,
  entries: List(Allowed),
) -> List(AllowListProblem) {
  let needed_modules =
    entries
    |> list.map(fn(entry) { entry.module })
    |> list.unique
  let inspected =
    index.sources(index)
    |> list.filter_map(fn(file) {
      let #(path, source) = file
      case layout.module_of(path) {
        Ok(module_name) ->
          case list.contains(needed_modules, module_name) {
            True ->
              case glance.module(source) {
                Ok(parsed) ->
                  Ok(#(
                    module_name,
                    Ok(
                      identity_externals(parsed)
                      |> list.map(fn(item) { #(item.0, item.1) }),
                    ),
                  ))
                Error(_) -> Ok(#(module_name, Error(path)))
              }
            False -> Error(Nil)
          }
        Error(Nil) -> Error(Nil)
      }
    })
  let parse_errors =
    list.filter_map(inspected, fn(item) {
      case item {
        #(_, Error(path)) -> Ok(ParseError(path))
        _ -> Error(Nil)
      }
    })
  let failed_modules =
    list.filter_map(inspected, fn(item) {
      case item {
        #(module_name, Error(_)) -> Ok(module_name)
        _ -> Error(Nil)
      }
    })
  let found_by_module =
    list.fold(inspected, dict.new(), fn(acc, item) {
      case item {
        #(module_name, Ok(found)) -> {
          let existing = dict.get(acc, module_name) |> result.unwrap([])
          dict.insert(acc, module_name, list.append(existing, found))
        }
        _ -> acc
      }
    })
  let stale =
    list.filter_map(entries, fn(entry) {
      case list.contains(failed_modules, entry.module) {
        True -> Error(Nil)
        False ->
          case dict.get(found_by_module, entry.module) {
            Ok(found) ->
              case list.contains(found, #(entry.function, entry.signature)) {
                True -> Error(Nil)
                False -> Ok(StaleEntry(entry))
              }
            Error(Nil) -> Ok(StaleEntry(entry))
          }
      }
    })
  list.append(parse_errors, stale)
}

pub fn describe_stale(problem: AllowListProblem) -> String {
  case problem {
    StaleEntry(entry) ->
      entry.module
      <> "."
      <> entry.function
      <> " ("
      <> entry.signature
      <> "): "
      <> name
      <> ": the allow-list entry matches no @external(erlang, \"gleam_stdlib\", \"identity\") binding with that signature. Update or delete it in tools/lint/src/albedo_lint/rules/unchecked_cast.gleam."
    ParseError(path) ->
      path
      <> ": "
      <> name
      <> ": could not parse file while checking unchecked_cast allow-list."
  }
}

fn check(
  index: Index,
  entries: List(Allowed),
  module: glance.Module,
  source: String,
) -> List(rule.RuleError) {
  let modules =
    index.paths_of(index, source)
    |> list.filter(layout.is_source)
    |> list.filter_map(layout.module_of)
    |> list.unique
  case modules {
    [] -> []
    _ ->
      identity_externals(module)
      |> list.filter_map(fn(found) {
        let #(function_name, signature, span) = found
        case
          list.any(modules, fn(path) {
            !is_allowed(entries, path, function_name, signature)
          })
        {
          True ->
            Ok(rule.error(
              message: function_name
                <> " ("
                <> signature
                <> ") declares an unreviewed gleam_stdlib:identity unchecked cast",
              details:,
              location: span,
            ))
          False -> Error(Nil)
        }
      })
  }
}

fn is_allowed(
  entries: List(Allowed),
  module: String,
  function: String,
  signature: String,
) -> Bool {
  list.any(entries, fn(entry) {
    entry.module == module
    && entry.function == function
    && entry.signature == signature
  })
}

fn identity_externals(
  module: glance.Module,
) -> List(#(String, String, glance.Span)) {
  list.flat_map(module.functions, fn(definition) {
    let function = definition.definition
    let function_name = function.name
    let span = function.location
    let signature = signature_of(function)
    list.filter_map(definition.attributes, fn(attribute) {
      case attribute {
        glance.Attribute(
          "external",
          [
            glance.Variable(_, "erlang"),
            glance.String(_, "gleam_stdlib"),
            glance.String(_, "identity"),
          ],
        ) -> Ok(#(function_name, signature, span))
        _ -> Error(Nil)
      }
    })
  })
}

/// Canonical parameter and return signature with module qualifiers stripped
/// from named types and type variables normalized (`a`, `b`, `c`, ...) in
/// order of first appearance.
fn signature_of(function: glance.Function) -> String {
  let #(vars, param_texts) =
    list.map_fold(function.parameters, dict.new(), fn(vars, param) {
      case param.type_ {
        Some(t) -> render_type(t, vars)
        None -> #(vars, "_")
      }
    })
  let #(_, return_text) = case function.return {
    Some(t) -> render_type(t, vars)
    None -> #(vars, "_")
  }
  let left = case param_texts {
    [one] -> one
    many -> "(" <> string.join(many, ", ") <> ")"
  }
  left <> " -> " <> return_text
}

fn render_type(
  t: glance.Type,
  vars: dict.Dict(String, String),
) -> #(dict.Dict(String, String), String) {
  case t {
    glance.NamedType(name:, parameters:, ..) ->
      case parameters {
        [] -> #(vars, name)
        _ -> {
          let #(vars, rendered) = render_types(parameters, vars)
          #(vars, name <> "(" <> string.join(rendered, ", ") <> ")")
        }
      }
    glance.TupleType(elements:, ..) -> {
      let #(vars, rendered) = render_types(elements, vars)
      #(vars, "#(" <> string.join(rendered, ", ") <> ")")
    }
    glance.FunctionType(parameters:, return:, ..) -> {
      let #(vars, rendered) = render_types(parameters, vars)
      let #(vars, ret) = render_type(return, vars)
      #(vars, "fn(" <> string.join(rendered, ", ") <> ") -> " <> ret)
    }
    glance.VariableType(name:, ..) ->
      case dict.get(vars, name) {
        Ok(normalized) -> #(vars, normalized)
        Error(Nil) -> {
          let normalized = var_name(dict.size(vars))
          #(dict.insert(vars, name, normalized), normalized)
        }
      }
    glance.HoleType(..) -> #(vars, "_")
  }
}

fn render_types(
  types: List(glance.Type),
  vars: dict.Dict(String, String),
) -> #(dict.Dict(String, String), List(String)) {
  list.map_fold(types, vars, fn(acc, item) { render_type(item, acc) })
}

fn var_name(index: Int) -> String {
  case index {
    0 -> "a"
    1 -> "b"
    2 -> "c"
    3 -> "d"
    4 -> "e"
    5 -> "f"
    _ -> "t" <> string.inspect(index)
  }
}
