//// Internal subsystem layering inside `apps/albedo/src/albedo`
//// (robot-docs/gleam-lint.md, "Core subsystem layering rule").
////
//// Core modules are grouped into eight ordered tiers (0..7). A module may
//// import its own subsystem or lower tiers; tiers 2..4 also allow peer
//// imports within the same tier. Leaf tiers (0..1) disallow cross-subsystem
//// imports at the same tier so foundation modules stay decoupled.
////
//// Three hard boundaries have zero exceptions:
//// - Only `albedo/http/*` and `albedo/lifecycle/*` may import `albedo/http/*`.
//// - Only `albedo/lifecycle/*` and `albedo` may import `albedo/lifecycle/server`.
//// - Nothing may import the root CLI entrypoint `albedo`.
////
//// Every remaining upward edge between tiers is audited individually in
//// `edges` per `#(source_module, target_module, reason)` and verified by
//// `albedo-lint --check-allowlists`.

import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/dict
import gleam/int
import gleam/list
import gleam/string
import glinter/rule
import simplifile

const name = "albedo_core_layers"

/// Audited upward edges between core subsystems, by exact
/// `#(source_module, target_module, reason)`. No entry may point into a
/// zero-exception boundary (`albedo/http/*` outside `http`/`lifecycle`,
/// `albedo/lifecycle/server` outside `lifecycle`/`albedo`, or root `albedo`).
pub const edges: List(#(String, String, String)) = [
  // Tier 2 (settings, storage, workspace) -> Tier 3/4
  #(
    "albedo/settings/core_settings",
    "albedo/model_loop/repetition",
    "declares the daemon-owned repetition settings section",
  ),
  #(
    "albedo/settings/core_settings",
    "albedo/session/family",
    "declares the daemon-owned agent family limits settings section",
  ),
  #(
    "albedo/storage/core_store",
    "albedo/history/conversation",
    "assembles core_tables.Tables with transcript conversation page operations",
  ),
  #(
    "albedo/storage/core_store",
    "albedo/session/family",
    "assembles core_tables.Tables with session family operations",
  ),
  #(
    "albedo/storage/core_store",
    "albedo/transfer/transfers",
    "assembles core_tables.Tables with session transfer operations",
  ),
  #(
    "albedo/storage/images",
    "albedo/kernel/cell_codec",
    "decodes stored cell payloads when scanning and migrating images",
  ),
  #(
    "albedo/storage/images",
    "albedo/kernel/cell_storage",
    "tracks and cleans image references held in cell storage",
  ),
  #(
    "albedo/storage/mail",
    "albedo/observation/bus",
    "broadcasts mail notifications on the observation bus after commit",
  ),
  #(
    "albedo/storage/migrations/pending_inputs_inbox",
    "albedo/session/turn",
    "decodes historical pending-input submission terms during migration",
  ),
  #(
    "albedo/storage/migrations/transcript_classes",
    "albedo/history/conversation",
    "decodes historical transcript rows during class backfill migration",
  ),
  #(
    "albedo/storage/requests",
    "albedo/observation/stream_trace",
    "persists and decodes request stream trace diagnostics",
  ),
  #(
    "albedo/storage/transcript_text",
    "albedo/history/conversation",
    "uses conversation.unread decoder to index transcript row text",
  ),
  #(
    "albedo/workspace/linked_summaries",
    "albedo/runtime",
    "queries active LinkedSummaryPlugin handlers from the runtime",
  ),
  #(
    "albedo/workspace/ssh",
    "albedo/kernel/environment",
    "builds Python environment variables for remote SSH helper processes",
  ),
  #(
    "albedo/workspace/ssh",
    "albedo/kernel/process_name",
    "names the local SSH Python helper executable",
  ),
  #(
    "albedo/workspace/ssh",
    "albedo/kernel/python_tree",
    "locates bundled Python helper scripts for SSH probes",
  ),
  #(
    "albedo/workspace/worktree",
    "albedo/observation/bus",
    "publishes worktree change events on the observation bus",
  ),
  // Tier 3 (acp, history, kernel, observation) -> Tier 4/6
  #(
    "albedo/acp/acp_attachments",
    "albedo/session/family",
    "checks session existence and ancestry when binding ACP attachments",
  ),
  #(
    "albedo/history/conversation",
    "albedo/session/family",
    "reads session family metadata alongside transcript queries",
  ),
  #(
    "albedo/history/conversation",
    "albedo/session/session_configuration",
    "reads and projects session configuration columns on conversation rows",
  ),
  #(
    "albedo/history/conversation",
    "albedo/session/session_lookup",
    "resolves session records for conversation reads",
  ),
  #(
    "albedo/history/conversation",
    "albedo/session/session_workspace",
    "resolves workspace metadata for conversation views",
  ),
  #(
    "albedo/history/history",
    "albedo/session/session_configuration",
    "reads session configuration when inspecting and forking history",
  ),
  #(
    "albedo/kernel/events",
    "albedo/session/command_state",
    "ensures a session kernel through command_state outside the session actor",
  ),
  #(
    "albedo/observation/events",
    "albedo/composition/selection",
    "encodes active extension selection payloads on live bus events",
  ),
  #(
    "albedo/observation/events",
    "albedo/runtime/state",
    "encodes runtime kernel state payloads on live bus events",
  ),
  #(
    "albedo/observation/events",
    "albedo/session/session_activity",
    "encodes session activity states on live bus events",
  ),
  #(
    "albedo/observation/events",
    "albedo/session/side_question",
    "encodes side-question state payloads on live bus events",
  ),
  #(
    "albedo/observation/inspection",
    "albedo/lifecycle/lifecycle",
    "reads daemon OS pid and lifecycle helpers for inspection snapshots",
  ),
  // Tier 4 (runtime, session) -> Tier 6 (lifecycle)
  #(
    "albedo/runtime/boot",
    "albedo/lifecycle/host_memory",
    "checks live kernel memory pressure before booting kernels and spares",
  ),
  #(
    "albedo/session",
    "albedo/lifecycle/lifecycle",
    "checks host directory validity during session workspace operations",
  ),
  #(
    "albedo/session/registry",
    "albedo/lifecycle/drain",
    "coordinates timed daemon drain during shutdown",
  ),
  #(
    "albedo/session/registry",
    "albedo/lifecycle/lifecycle",
    "triggers daemon halt after session and runtime drain completes",
  ),
  #(
    "albedo/session/registry",
    "albedo/lifecycle/maintenance",
    "starts and stops periodic daemon maintenance sweeps",
  ),
  // Tier 5 (http) -> Tier 6 (lifecycle)
  #(
    "albedo/http/http_iroh",
    "albedo/lifecycle/iroh",
    "adapts the daemon iroh pairing actor to HTTP routes",
  ),
  #(
    "albedo/http/http_iroh",
    "albedo/lifecycle/iroh_relay",
    "adapts iroh relay configuration and status to HTTP routes",
  ),
  #(
    "albedo/http/http_iroh",
    "albedo/lifecycle/pairing",
    "adapts iroh pairing grant and ticket state to HTTP routes",
  ),
]

/// A problem found while verifying `edges` against core source files on disk.
pub type EdgeProblem {
  /// The source module exists and parses, but no longer imports `target`.
  StaleEdge(source: String, target: String)
  /// The source module file does not exist under the project root.
  MissingModule(source: String, target: String)
  /// The import is already permitted by the tier hierarchy and needs no edge.
  UnneededEdge(source: String, target: String)
  /// The entry attempts to allow a zero-exception boundary import.
  ForbiddenEdge(source: String, target: String)
  /// The entry references an unclassified core subsystem (`albedo/<subsystem>`).
  UnclassifiedEdge(source: String, target: String, subsystem: String)
  /// Reading the source file failed for a reason other than absence (`Enoent`).
  UnreadableFile(path: String, reason: simplifile.FileError)
  /// The source file could not be parsed by Glance.
  ParseError(path: String)
}

type Subsystem {
  Root
  Child(String)
}

type SourceInspection {
  SourceImports(List(String))
  SourceMissing
  SourceUnreadable(path: String, reason: simplifile.FileError)
  SourceParseError(path: String)
}

type ImportVerdict {
  AllowedByTier
  HardForbidden(message: String, details: String)
  UpwardViolation(
    source_subsystem: String,
    source_tier: Int,
    target_subsystem: String,
    target_tier: Int,
  )
  UnclassifiedSubsystem(subsystem: String)
}

/// The top-level subsystem of a core module path: exact root `"albedo"` maps
/// to `Root`, while `"albedo/<subsystem>/..."` (including `"albedo/albedo/..."`)
/// maps to `Child(<subsystem>)`.
fn subsystem_of(module_name: String) -> Result(Subsystem, Nil) {
  case module_name {
    "albedo" -> Ok(Root)
    _ ->
      case string.split(module_name, "/") {
        ["albedo", subsystem, ..] if subsystem != "" -> Ok(Child(subsystem))
        _ -> Error(Nil)
      }
  }
}

fn subsystem_name(subsystem: Subsystem) -> String {
  case subsystem {
    Root -> "albedo"
    Child(name) -> name
  }
}

/// The architectural tier (0..7) of a core subsystem under
/// `apps/albedo/src/albedo`. Tier 7 is reserved strictly for the root `albedo`
/// module, never for a child directory `albedo/albedo/*`.
fn tier_of(subsystem: Subsystem) -> Result(Int, Nil) {
  case subsystem {
    Child("generated") -> Ok(0)
    Child("refusal") | Child("network") | Child("accounts") -> Ok(1)
    Child("settings")
    | Child("usage")
    | Child("storage")
    | Child("attachments")
    | Child("workspace") -> Ok(2)
    Child("kernel")
    | Child("commands")
    | Child("history")
    | Child("observation")
    | Child("acp") -> Ok(3)
    Child("composition")
    | Child("acp_client")
    | Child("context")
    | Child("model_loop")
    | Child("runtime")
    | Child("session")
    | Child("transfer") -> Ok(4)
    Child("http") -> Ok(5)
    Child("lifecycle") -> Ok(6)
    Root -> Ok(7)
    Child(_) -> Error(Nil)
  }
}

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name:,
    default_severity: rule.Warning,
    run: fn(module, source) { check(index, edges, module, source) },
  )
}

/// The rule with an explicit edge list, for tests.
pub fn rule_with(
  index: Index,
  edge_list: List(#(String, String, String)),
) -> rule.Rule {
  rule.module_rule_from_fn(
    name:,
    default_severity: rule.Warning,
    run: fn(module, source) { check(index, edge_list, module, source) },
  )
}

/// Verifies every `#(source_module, target_module, reason)` entry in
/// `edge_list` against core source files under `root`, distinguishing
/// unreadable files, parse errors, missing modules, unneeded/forbidden edges,
/// and stale edges whose import was removed.
pub fn stale_edges(
  root: String,
  edge_list: List(#(String, String, String)),
) -> List(EdgeProblem) {
  let prefix = case string.ends_with(root, "/") {
    True -> root
    False -> root <> "/"
  }
  let needed_sources =
    edge_list
    |> list.map(fn(edge) { edge.0 })
    |> list.unique
  let inspected =
    list.map(needed_sources, fn(source_module) {
      #(source_module, inspect_source(prefix, source_module))
    })
  let by_source = dict.from_list(inspected)
  let file_errors =
    list.filter_map(inspected, fn(item) {
      case item.1 {
        SourceUnreadable(path:, reason:) -> Ok(UnreadableFile(path:, reason:))
        SourceParseError(path:) -> Ok(ParseError(path:))
        SourceImports(_) | SourceMissing -> Error(Nil)
      }
    })
  let edge_problems =
    list.filter_map(edge_list, fn(edge) {
      let #(source_module, target_module, _) = edge
      case classify_import(source_module, target_module) {
        HardForbidden(_, _) ->
          Ok(ForbiddenEdge(source: source_module, target: target_module))
        AllowedByTier ->
          Ok(UnneededEdge(source: source_module, target: target_module))
        UnclassifiedSubsystem(subsystem:) ->
          Ok(UnclassifiedEdge(
            source: source_module,
            target: target_module,
            subsystem:,
          ))
        UpwardViolation(..) ->
          case dict.get(by_source, source_module) {
            Ok(SourceImports(imported)) ->
              case list.contains(imported, target_module) {
                True -> Error(Nil)
                False ->
                  Ok(StaleEdge(source: source_module, target: target_module))
              }
            Ok(SourceMissing) | Error(Nil) ->
              Ok(MissingModule(source: source_module, target: target_module))
            Ok(SourceUnreadable(..)) | Ok(SourceParseError(..)) -> Error(Nil)
          }
      }
    })
  list.append(file_errors, edge_problems)
}

pub fn describe_stale(problem: EdgeProblem) -> String {
  case problem {
    StaleEdge(source:, target:) ->
      source
      <> ": "
      <> name
      <> ": the edge entry for "
      <> target
      <> " matches no import. Delete it from tools/lint/src/albedo_lint/rules/core_layers.gleam."
    MissingModule(source:, target:) ->
      source
      <> ": "
      <> name
      <> ": the source module for edge -> "
      <> target
      <> " does not exist. Update or delete it in tools/lint/src/albedo_lint/rules/core_layers.gleam."
    UnneededEdge(source:, target:) ->
      source
      <> ": "
      <> name
      <> ": the edge entry for "
      <> target
      <> " is already permitted by tier rules. Delete it from tools/lint/src/albedo_lint/rules/core_layers.gleam."
    ForbiddenEdge(source:, target:) ->
      source
      <> ": "
      <> name
      <> ": the edge entry for "
      <> target
      <> " crosses a zero-exception boundary and is not allowed. Remove the import and delete the entry from tools/lint/src/albedo_lint/rules/core_layers.gleam."
    UnclassifiedEdge(source:, target:, subsystem:) ->
      source
      <> ": "
      <> name
      <> ": the edge entry for "
      <> target
      <> " names unclassified core subsystem albedo/"
      <> subsystem
      <> ". Assign the subsystem a tier in tier_of or delete the entry from tools/lint/src/albedo_lint/rules/core_layers.gleam."
    UnreadableFile(path:, reason:) ->
      path
      <> ": "
      <> name
      <> ": could not read file while checking core_layers edges ("
      <> simplifile.describe_error(reason)
      <> ")."
    ParseError(path:) ->
      path
      <> ": "
      <> name
      <> ": could not parse file while checking core_layers edges."
  }
}

fn inspect_source(prefix: String, source_module: String) -> SourceInspection {
  let app_path = "apps/albedo/src/" <> source_module <> ".gleam"
  let flat_path = "src/" <> source_module <> ".gleam"
  case read_candidate(prefix, app_path) {
    Ok(text) -> parse_imports(app_path, text)
    Error(simplifile.Enoent) ->
      case read_candidate(prefix, flat_path) {
        Ok(text) -> parse_imports(flat_path, text)
        Error(simplifile.Enoent) -> SourceMissing
        Error(reason) -> SourceUnreadable(path: flat_path, reason:)
      }
    Error(reason) -> SourceUnreadable(path: app_path, reason:)
  }
}

fn read_candidate(
  prefix: String,
  relative_path: String,
) -> Result(String, simplifile.FileError) {
  simplifile.read(prefix <> relative_path)
}

fn parse_imports(path: String, source: String) -> SourceInspection {
  case glance.module(source) {
    Ok(parsed) ->
      SourceImports(
        parsed.imports
        |> list.map(fn(definition) { definition.definition.module })
        |> list.unique,
      )
    Error(_) -> SourceParseError(path:)
  }
}

fn check(
  index: Index,
  edge_list: List(#(String, String, String)),
  module: glance.Module,
  source: String,
) -> List(rule.RuleError) {
  let modules =
    index.paths_of(index, source)
    |> list.filter(is_core)
    |> list.filter_map(layout.module_of)
    |> list.filter(is_albedo_module)
    |> list.unique
  case modules {
    [] -> []
    _ ->
      module.imports
      |> list.flat_map(fn(definition) {
        let imported = definition.definition.module
        let location = definition.definition.location
        case is_albedo_module(imported) {
          False -> []
          True ->
            list.filter_map(modules, fn(source_module) {
              check_edge(edge_list, source_module, imported, location)
            })
        }
      })
      |> list.unique
  }
}

fn check_edge(
  edge_list: List(#(String, String, String)),
  source_module: String,
  target_module: String,
  location: glance.Span,
) -> Result(rule.RuleError, Nil) {
  case classify_import(source_module, target_module) {
    AllowedByTier -> Error(Nil)
    HardForbidden(message:, details:) ->
      Ok(rule.error(message:, details:, location:))
    UnclassifiedSubsystem(subsystem:) ->
      Ok(rule.error(
        message: "albedo/"
          <> subsystem
          <> " is an unclassified core subsystem in import "
          <> source_module
          <> " -> "
          <> target_module,
        details: "Assign this subsystem a tier in tier_of inside tools/lint/src/albedo_lint/rules/core_layers.gleam and document it in robot-docs/gleam-lint.md.",
        location:,
      ))
    UpwardViolation(
      source_subsystem:,
      source_tier:,
      target_subsystem:,
      target_tier:,
    ) ->
      case is_allowed_edge(edge_list, source_module, target_module) {
        True -> Error(Nil)
        False ->
          Ok(rule.error(
            message: source_module
              <> " (tier "
              <> int.to_string(source_tier)
              <> ", "
              <> source_subsystem
              <> ") imports "
              <> target_module
              <> " (tier "
              <> int.to_string(target_tier)
              <> ", "
              <> target_subsystem
              <> ")",
            details: "Keep core imports pointing downward across tiers (0..7). Move shared types or helpers to a lower subsystem or invert the dependency with a callback instead of adding an upward edge.",
            location:,
          ))
      }
  }
}

fn classify_import(
  source_module: String,
  target_module: String,
) -> ImportVerdict {
  case subsystem_of(source_module), subsystem_of(target_module) {
    Ok(source_subsystem), Ok(target_subsystem) ->
      case
        hard_forbidden_verdict(
          source_module,
          target_module,
          source_subsystem,
          target_subsystem,
        )
      {
        Ok(verdict) -> verdict
        Error(Nil) -> tier_verdict(source_subsystem, target_subsystem)
      }
    _, _ -> AllowedByTier
  }
}

fn hard_forbidden_verdict(
  source_module: String,
  target_module: String,
  source_subsystem: Subsystem,
  target_subsystem: Subsystem,
) -> Result(ImportVerdict, Nil) {
  let forbidden_http =
    target_subsystem == Child("http")
    && source_subsystem != Child("http")
    && source_subsystem != Child("lifecycle")
  let forbidden_server =
    target_module == "albedo/lifecycle/server"
    && source_subsystem != Child("lifecycle")
    && source_module != "albedo"
  case target_module == "albedo", forbidden_http, forbidden_server {
    True, _, _ ->
      Ok(HardForbidden(
        message: "albedo is the CLI entrypoint and must not be imported from "
          <> source_module,
        details: "Move shared startup or CLI helpers out of the root albedo module into an owning subsystem.",
      ))
    _, True, _ ->
      Ok(HardForbidden(
        message: target_module
          <> " is an HTTP adapter module imported from "
          <> source_module,
        details: "Only albedo/http/* and albedo/lifecycle/* may import albedo/http/* (zero exceptions). Move shared domain types or helpers into a lower core subsystem.",
      ))
    _, _, True ->
      Ok(HardForbidden(
        message: "albedo/lifecycle/server is the daemon server entrypoint imported from "
          <> source_module,
        details: "Only albedo/lifecycle/* and albedo may import albedo/lifecycle/server (zero exceptions). Invert the dependency with a callback or move shared helpers to a lower subsystem.",
      ))
    False, False, False -> Error(Nil)
  }
}

fn tier_verdict(
  source_subsystem: Subsystem,
  target_subsystem: Subsystem,
) -> ImportVerdict {
  case tier_of(source_subsystem), tier_of(target_subsystem) {
    Error(Nil), _ -> UnclassifiedSubsystem(subsystem_name(source_subsystem))
    _, Error(Nil) -> UnclassifiedSubsystem(subsystem_name(target_subsystem))
    Ok(source_tier), Ok(target_tier) ->
      case
        source_subsystem == target_subsystem
        || target_tier < source_tier
        || { target_tier == source_tier && source_tier >= 2 }
      {
        True -> AllowedByTier
        False ->
          UpwardViolation(
            source_subsystem: subsystem_name(source_subsystem),
            source_tier:,
            target_subsystem: subsystem_name(target_subsystem),
            target_tier:,
          )
      }
  }
}

fn is_allowed_edge(
  edge_list: List(#(String, String, String)),
  source_module: String,
  target_module: String,
) -> Bool {
  list.any(edge_list, fn(edge) {
    edge.0 == source_module && edge.1 == target_module
  })
}

fn is_albedo_module(module_name: String) -> Bool {
  module_name == "albedo" || string.starts_with(module_name, "albedo/")
}

/// A source file under `apps/albedo/src/` (or fixture `src/`).
fn is_core(path: String) -> Bool {
  layout.is_source(path)
  && {
    case layout.package_of(path) {
      Error(Nil) | Ok(#("apps/albedo", "albedo")) -> True
      _ -> False
    }
  }
}
