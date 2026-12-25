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
import gleam/option.{None, Some}

const publishers = [
  "honcho",
  "photon",
  "mcp",
  "schedule",
  "mcp_channels",
  "mcp_resources",
]

pub fn snapshot(registry: Subject(Message)) -> json.Json {
  let observed =
    within.run(5000, fn() {
      case registry.host(registry) {
        Ok(host) ->
          list.map(publishers, fn(publisher) {
            #(publisher, bounded(runtime.peers(host), publisher))
          })
        Error(_) -> unavailable()
      }
    })
  let entries = case observed {
    Ok(values) -> values
    Error(Nil) -> unavailable()
  }
  json.object([#("coverage_complete", json.bool(False)), ..entries])
}

fn unavailable() -> List(#(String, json.Json)) {
  list.map(publishers, fn(publisher) { #(publisher, status("unavailable")) })
}

fn bounded(registry: peers.Peers, publisher: String) -> json.Json {
  case within.run(750, fn() { observe(registry, publisher) }) {
    Ok(value) -> value
    Error(Nil) -> status("unavailable")
  }
}

fn observe(registry: peers.Peers, publisher: String) -> json.Json {
  case peers.lookup_status(registry, key(publisher)) {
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

fn key(publisher: String) -> peers.Key(release_queue.Observer) {
  case publisher {
    "mcp_channels" -> peers.release_queue_part("mcp", "channels")
    "mcp_resources" -> peers.release_queue_part("mcp", "resources")
    _ -> peers.release_queue(publisher)
  }
}

fn status(value: String) -> json.Json {
  json.object([#("status", json.string(value))])
}

fn encode(snapshot: release_queue.Snapshot) -> json.Json {
  let activity = case snapshot.activity {
    Some(activity) -> [
      #("running", json.int(activity.running)),
      #("queued", json.int(activity.queued)),
      #("dirty", json.int(activity.dirty)),
      #("retry_timers", json.int(activity.retry_timers)),
      #("recovering", json.bool(activity.recovering)),
    ]
    None -> [#("activity", json.null())]
  }
  json.object([
    #("status", json.string("observed")),
    #("coverage_complete", json.bool(snapshot.coverage_complete)),
    #("runtime_counts", counts(snapshot.runtime_counts)),
    #("durable_counts", counts(snapshot.durable_counts)),
    ..activity
  ])
}

fn counts(values: List(#(String, Int))) -> json.Json {
  json.object(list.map(values, fn(count) { #(count.0, json.int(count.1)) }))
}
