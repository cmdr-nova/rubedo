//// glinter with albedo's own rules. `test/gleam-lint.sh` runs it against the
//// checkout; the rules are configured in the root gleam.toml next to the
//// built-in ones. `--erlang-registrations` runs the Erlang source check from
//// `albedo_lint/erlang_registrations`, and `--check-allowlists` verifies that
//// the Gleam allow-lists in `tools/lint` have no stale entries or parse errors
//// against the checkout.

import albedo_lint/erlang_registrations
import albedo_lint/index
import albedo_lint/registrations
import albedo_lint/rules/actor_call
import albedo_lint/rules/clock
import albedo_lint/rules/core_extension_import
import albedo_lint/rules/core_layers
import albedo_lint/rules/env_owner
import albedo_lint/rules/extension_capability
import albedo_lint/rules/extension_external
import albedo_lint/rules/extension_raw_store
import albedo_lint/rules/extension_spawn
import albedo_lint/rules/file_owner
import albedo_lint/rules/http_options
import albedo_lint/rules/logging_owner
import albedo_lint/rules/nolint_reason
import albedo_lint/rules/package_external
import albedo_lint/rules/process_registration
import albedo_lint/rules/refusal_owner
import albedo_lint/rules/resolve_within
import albedo_lint/rules/sqlite_close
import albedo_lint/rules/store_discipline
import albedo_lint/rules/table_ownership
import albedo_lint/rules/term_codec
import albedo_lint/rules/text_decisions
import albedo_lint/rules/text_scalars
import albedo_lint/rules/token_estimates
import albedo_lint/rules/unchecked_cast
import albedo_lint/rules/unicode_owner
import albedo_lint/rules/unused_exports
import argv
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import glinter
import glinter/rule
import simplifile
import tom

pub fn main() -> Nil {
  let arguments = argv.load().arguments
  let root = project_root(arguments)
  case
    list.contains(arguments, "--erlang-registrations"),
    list.contains(arguments, "--check-allowlists")
  {
    True, _ -> erlang_registrations_main(root)
    _, True -> check_allowlists_main(root)
    False, False -> {
      let unused_exports_severity = configured_unused_exports_severity(root)
      use index <- scoped_for_run(root, unused_exports_severity)
      check_sql_sources(index)
      let extra_rules = [
        text_scalars.rule(index),
        text_decisions.rule(index),
        token_estimates.rule(index),
        actor_call.rule(index),
        clock.rule(index),
        env_owner.rule(index),
        file_owner.rule(index),
        logging_owner.rule(index),
        store_discipline.rule(index),
        term_codec.rule(index),
        unchecked_cast.rule(index),
        unicode_owner.rule(index),
        extension_external.rule(index),
        extension_spawn.rule(index),
        core_extension_import.rule(index),
        core_layers.rule(index),
        process_registration.rule(index),
        package_external.rule(index),
        extension_raw_store.rule(index),
        table_ownership.rule(index),
        table_ownership.runtime_sql_rule(index),
        extension_capability.rule(index),
        nolint_reason.rule(),
        sqlite_close.rule(index),
        resolve_within.rule(index),
        http_options.rule(index),
        refusal_owner.rule(index),
      ]
      let extra_rules = case unused_exports_severity {
        Some(severity) ->
          list.append(extra_rules, [
            unused_exports.rule_with_severity(index, severity),
          ])
        None -> extra_rules
      }
      glinter.run(extra_rules:)
    }
  }
}

fn scoped_for_run(
  root: String,
  unused_exports_severity: Option(rule.Severity),
  body: fn(index.Index) -> a,
) -> a {
  case unused_exports_severity {
    Some(_) -> index.scoped(root, body)
    None -> index.scoped_for_allowlists(root, body)
  }
}

fn configured_unused_exports_severity(root: String) -> Option(rule.Severity) {
  let prefix = case string.ends_with(root, "/") {
    True -> root
    False -> root <> "/"
  }
  case simplifile.read(prefix <> "gleam.toml") {
    Error(_) -> None
    Ok(text) ->
      case tom.parse(text) {
        Error(_) -> None
        Ok(document) ->
          case
            tom.get_string(document, [
              "tools",
              "glinter",
              "rules",
              "albedo_unused_exports",
            ])
          {
            Ok("error") -> Some(rule.Error)
            Ok("warning") -> Some(rule.Warning)
            _ -> None
          }
      }
  }
}

fn check_sql_sources(indexed: index.Index) -> Nil {
  case table_ownership.sql_source_errors(indexed) {
    [] -> Nil
    findings -> {
      list.each(findings, fn(finding) {
        let #(path, error) = finding
        io.println_error(
          path <> ": albedo_table_ownership: " <> rule.error_message(error),
        )
      })
      halt(1)
    }
  }
}

fn check_allowlists_main(root: String) -> Nil {
  use index <- index.scoped_for_allowlists(root)
  let messages =
    list.flatten([
      process_registration.stale_entries(root, registrations.entries())
        |> list.map(process_registration.describe_stale),
      file_owner.stale_edges(index, file_owner.edges)
        |> list.map(file_owner.describe_stale),
      logging_owner.stale_edges(index, logging_owner.edges)
        |> list.map(logging_owner.describe_stale),
      unchecked_cast.stale_entries(index, unchecked_cast.reviewed)
        |> list.map(unchecked_cast.describe_stale),
      core_layers.stale_edges(root, core_layers.edges)
        |> list.map(core_layers.describe_stale),
    ])
  case messages {
    [] -> Nil
    _ -> {
      list.each(messages, io.println_error)
      halt(1)
    }
  }
}

fn erlang_registrations_main(root: String) -> Nil {
  case erlang_registrations.check(root, registrations.entries()) {
    [] -> Nil
    findings -> {
      list.each(findings, fn(finding) {
        io.println_error(erlang_registrations.describe(finding))
      })
      halt(1)
    }
  }
}

@external(erlang, "erlang", "halt")
fn halt(status: Int) -> Nil

fn project_root(arguments: List(String)) -> String {
  case arguments {
    ["--project", directory, ..] -> directory
    [_, ..rest] -> project_root(rest)
    [] -> "."
  }
}
