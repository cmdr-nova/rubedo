//// Read-only release inventory for the authenticated local observer.

import albedo/commands/terminals
import albedo/lifecycle/release_admission
import albedo/lifecycle/release_queues
import albedo/runtime
import albedo/session/registry.{type Message}
import albedo_sdk/release_operations
import gleam/erlang/process.{type Subject}
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result

pub fn snapshot(
  registry: Subject(Message),
  gate: release_admission.Gate,
) -> json.Json {
  let #(enabled, accepting, active, uncertain) = release_admission.status(gate)
  json.object([
    #("enabled", json.bool(enabled)),
    #("accepting", json.bool(accepting)),
    #("active_handlers", json.int(active)),
    #("uncertain", json.bool(uncertain)),
    #("background", release_background(registry)),
    #("runtime", release_runtime(registry)),
    #("terminals", release_terminals()),
    #("operations", release_operations_status()),
    #("extension_queues", release_queues.snapshot(registry)),
    #("quiescence_proven", json.bool(False)),
  ])
}

fn release_operations_status() -> json.Json {
  let #(enabled, mode, active, uncertain, durable, drained, counts) =
    release_operations.status()
  json.object([
    #("enabled", json.bool(enabled)),
    #("mode", json.string(mode)),
    #("active", json.int(active)),
    #("uncertain", json.bool(uncertain)),
    #("durable", json.bool(durable)),
    #("tracked_drained", json.bool(drained)),
    #("extension_job_coverage_complete", json.bool(False)),
    #(
      "counts",
      json.object(list.map(counts, fn(count) { #(count.0, json.int(count.1)) })),
    ),
  ])
}

fn release_runtime(registry: Subject(Message)) -> json.Json {
  case registry.host(registry) {
    Error(_) -> json.null()
    Ok(host) -> runtime.release_inventory(host) |> result.unwrap(json.null())
  }
}

fn release_terminals() -> json.Json {
  case terminals.release_count() {
    Ok(None) -> json.object([#("manager_present", json.bool(False))])
    Ok(Some(count)) ->
      json.object([
        #("manager_present", json.bool(True)),
        #("tracked_workers", json.int(count)),
      ])
    Error(_) -> json.null()
  }
}

fn release_background(registry: Subject(Message)) -> json.Json {
  case registry.release_activity(registry) {
    Error(_) -> json.null()
    Ok(activity) ->
      json.object([
        #("configured", json.bool(activity.background_configured)),
        #("accepting", json.bool(activity.background_accepting)),
        #("scheduler_active", json.bool(activity.scheduler_active)),
        #("maintenance_active", json.bool(activity.maintenance_active)),
        #(
          "mail_notification_pending",
          json.bool(activity.mail_notification_pending),
        ),
        #("loaded_workers", json.int(activity.loaded_workers)),
        #("running_workers", json.int(activity.running_workers)),
        #(
          "resumable_or_importing_sessions",
          json.int(activity.resumable_or_importing_sessions),
        ),
        #("mail_recipients", json.int(activity.mail_recipients)),
        #("queued_mail_rows", json.int(activity.queued_mail_rows)),
      ])
  }
}
