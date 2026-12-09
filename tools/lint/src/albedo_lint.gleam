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
import albedo_lint/rules/atomics_owner
import albedo_lint/rules/banned_stdlib
import albedo_lint/rules/base64_owner
import albedo_lint/rules/clock
import albedo_lint/rules/core_extension_import
import albedo_lint/rules/core_layers
import albedo_lint/rules/dynamic_atom
import albedo_lint/rules/env_owner
import albedo_lint/rules/extension_capability
import albedo_lint/rules/extension_external
import albedo_lint/rules/extension_isolation
import albedo_lint/rules/extension_raw_store
import albedo_lint/rules/extension_spawn
import albedo_lint/rules/file_owner
import albedo_lint/rules/http_options
import albedo_lint/rules/logging_owner
import albedo_lint/rules/nolint_reason
import albedo_lint/rules/os_owner
import albedo_lint/rules/package_external
import albedo_lint/rules/package_layers
import albedo_lint/rules/process_local_owner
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
import albedo_lint/rules/unique_integer_owner
import albedo_lint/rules/unused_exports
import argv
import gleam/dict
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set.{type Set}
import gleam/string
import glinter
import glinter/config
import glinter/ignore
import glinter/rule
import glinter/rules/function_complexity
import glinter/source
import simplifile

pub fn main() -> Nil {
  let arguments = argv.load().arguments
  let #(project_dir, cli_paths) = parse_cli_args(arguments)
  let root = option.unwrap(project_dir, ".")
  case
    list.contains(arguments, "--erlang-registrations"),
    list.contains(arguments, "--check-allowlists")
  {
    True, _ -> erlang_registrations_main(root)
    _, True -> check_allowlists_main(root)
    False, False -> {
      let project_prefix = case project_dir {
        Some(dir) ->
          case string.ends_with(dir, "/") {
            True -> dir
            False -> dir <> "/"
          }
        None -> ""
      }
      let cfg = load_config(project_prefix <> "gleam.toml")
      let unused_exports_severity = configured_unused_exports_severity(cfg)
      use index <- scoped_for_run(root, unused_exports_severity)
      check_sql_sources(index)
      let extra_rules = [
        text_scalars.rule(index),
        text_decisions.rule(index),
        token_estimates.rule(index),
        actor_call.rule(index),
        atomics_owner.rule(index),
        base64_owner.rule(index),
        clock.rule(index),
        dynamic_atom.rule(index),
        env_owner.rule(index),
        file_owner.rule(index),
        logging_owner.rule(index),
        os_owner.rule(index),
        process_local_owner.rule(index),
        store_discipline.rule(index),
        term_codec.rule(index),
        unchecked_cast.rule(index),
        unicode_owner.rule(index),
        unique_integer_owner.rule(index),
        extension_external.rule(index),
        extension_isolation.rule(index),
        extension_spawn.rule(index),
        core_extension_import.rule(index),
        core_layers.rule(index),
        process_registration.rule(index),
        package_external.rule(index),
        package_layers.rule(index),
        banned_stdlib.rule(index),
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
        Some(severity) -> {
          let targets = target_file_set(project_prefix, cli_paths, cfg)
          list.append(extra_rules, [
            unused_exports.rule_for_files(index, severity, Some(targets)),
          ])
        }
        None -> extra_rules
      }
      glinter.run(extra_rules: complexity_rules(cfg, extra_rules))
    }
  }
}

// Glinter 2.19.2 enables its built-in check from config but emits its
// default Off severity. Keep its visitor and supply the profile's severity.
fn complexity_rules(
  cfg: config.Config,
  rules: List(rule.Rule),
) -> List(rule.Rule) {
  let name = "albedo_function_complexity"
  case config.resolve_severity(cfg, name, fn() { Error(Nil) }) {
    Error(Nil) -> rules
    Ok(severity) -> {
      let builtin = function_complexity.rule()
      [
        rule.module_rule_from_fn(
          name: name,
          default_severity: severity,
          run: fn(module, source) {
            rule.run_on_module(builtin, module, source)
          },
        ),
        ..rules
      ]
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

fn load_config(path: String) -> config.Config {
  case simplifile.read(path) {
    Error(_) -> config.default()
    Ok(text) ->
      case config.parse(text) {
        Error(_) -> config.default()
        Ok(cfg) -> cfg
      }
  }
}

fn configured_unused_exports_severity(
  cfg: config.Config,
) -> Option(rule.Severity) {
  case dict.get(cfg.rules, "albedo_unused_exports") {
    Ok(Some(config.SeverityError)) -> Some(rule.Error)
    Ok(Some(config.SeverityWarning)) -> Some(rule.Warning)
    _ -> None
  }
}

fn target_file_set(
  project_prefix: String,
  cli_paths: List(String),
  cfg: config.Config,
) -> Set(String) {
  let effective_paths = case cli_paths {
    [] ->
      case cfg.include {
        [] -> [project_prefix <> "src/"]
        dirs -> list.map(dirs, fn(dir) { project_prefix <> dir })
      }
    _ ->
      list.map(cli_paths, fn(path) {
        case string.starts_with(path, "/") || project_prefix == "" {
          True -> path
          False -> project_prefix <> path
        }
      })
  }
  discover_gleam_files(effective_paths)
  |> list.map(source.strip_prefix(_, project_prefix))
  |> list.filter(fn(file) { !ignore.is_file_excluded(file, cfg.exclude) })
  |> set.from_list
}

fn discover_gleam_files(paths: List(String)) -> List(String) {
  list.flat_map(paths, fn(path) {
    case simplifile.is_directory(path) {
      Ok(True) ->
        case simplifile.get_files(path) {
          Ok(files) -> list.filter(files, string.ends_with(_, ".gleam"))
          Error(_) -> []
        }
      _ ->
        case string.ends_with(path, ".gleam") {
          True -> [path]
          False -> []
        }
    }
  })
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
  case index.discovery_errors(index) {
    [] -> Nil
    errors -> {
      list.each(errors, fn(entry) {
        let #(path, reason) = entry
        io.println_error(
          path
          <> ": could not inspect workspace while checking allowlists ("
          <> simplifile.describe_error(reason)
          <> ").",
        )
      })
      halt(1)
    }
  }
  let messages =
    list.flatten([
      process_registration.stale_entries(root, registrations.entries())
        |> list.map(process_registration.describe_stale),
      dynamic_atom.stale_edges(index, dynamic_atom.edges)
        |> list.map(dynamic_atom.describe_stale),
      file_owner.stale_edges(index, file_owner.edges)
        |> list.map(file_owner.describe_stale),
      logging_owner.stale_edges(index, logging_owner.edges)
        |> list.map(logging_owner.describe_stale),
      os_owner.stale_edges(index, os_owner.edges)
        |> list.map(os_owner.describe_stale),
      process_local_owner.stale_edges(index, process_local_owner.edges)
        |> list.map(process_local_owner.describe_stale),
      unique_integer_owner.stale_edges(index, unique_integer_owner.edges)
        |> list.map(unique_integer_owner.describe_stale),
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

/// Resolves `--project <dir>` from CLI arguments, matching glinter's
/// last-flag-wins semantics.
pub fn project_root(arguments: List(String)) -> String {
  let #(project_dir, _) = parse_cli_args(arguments)
  option.unwrap(project_dir, ".")
}

fn parse_cli_args(arguments: List(String)) -> #(Option(String), List(String)) {
  let #(project_dir, reversed_paths) = parse_cli_args_loop(arguments, None, [])
  #(project_dir, list.reverse(reversed_paths))
}

fn parse_cli_args_loop(
  arguments: List(String),
  project_dir: Option(String),
  paths: List(String),
) -> #(Option(String), List(String)) {
  case arguments {
    [] -> #(project_dir, paths)
    ["--project", directory, ..rest] ->
      parse_cli_args_loop(rest, Some(directory), paths)
    ["--format", _, ..rest] -> parse_cli_args_loop(rest, project_dir, paths)
    ["--stats", ..rest]
    | ["--erlang-registrations", ..rest]
    | ["--check-allowlists", ..rest] ->
      parse_cli_args_loop(rest, project_dir, paths)
    [path, ..rest] -> parse_cli_args_loop(rest, project_dir, [path, ..paths])
  }
}
