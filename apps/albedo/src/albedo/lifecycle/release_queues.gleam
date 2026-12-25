//// Host adapter for extension-owned queue inventories. Do not call extension
//// internals or inspect their tables from the lifecycle layer.

import albedo/runtime
import albedo/session/registry.{type Message}
import albedo_process/within
import albedo_sdk/peers
import albedo_sdk/release_queue
import gleam/erlang/process.{type Subject}
import gleam/json
import gleam/list

pub fn snapshot(registry: Subject(Message)) -> json.Json {
  let observed =
    within.run(2000, fn() {
      case registry.host(registry) {
        Ok(host) -> observe(runtime.peers(host), "honcho")
        Error(_) -> status("unavailable")
      }
    })
  let honcho = case observed {
    Ok(value) -> value
    Error(Nil) -> status("unavailable")
  }
  json.object([
    #("coverage_complete", json.bool(False)),
    #("honcho", honcho),
  ])
}

fn observe(registry: peers.Peers, publisher: String) -> json.Json {
  case peers.lookup_status(registry, peers.release_queue(publisher)) {
    peers.Present(observe) ->
      case observe() {
        Ok(snapshot) -> encode(snapshot)
        Error(_) -> status("unavailable")
      }
    peers.NotInstalled -> status("not_installed")
    peers.Starting -> status("starting")
    peers.Unavailable -> status("unavailable")
  }
}

fn status(value: String) -> json.Json {
  json.object([#("status", json.string(value))])
}

fn encode(snapshot: release_queue.Snapshot) -> json.Json {
  let activity = snapshot.activity
  json.object([
    #("status", json.string("observed")),
    #("running", json.int(activity.running)),
    #("queued", json.int(activity.queued)),
    #("dirty", json.int(activity.dirty)),
    #("retry_timers", json.int(activity.retry_timers)),
    #("recovering", json.bool(activity.recovering)),
    #("coverage_complete", json.bool(snapshot.coverage_complete)),
    #(
      "durable_counts",
      json.object(
        list.map(snapshot.durable_counts, fn(count) {
          #(count.0, json.int(count.1))
        }),
      ),
    ),
  ])
}
