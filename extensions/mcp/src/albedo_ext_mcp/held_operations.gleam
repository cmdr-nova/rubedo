//// Held MCP operation leases outlive the initial request acknowledgement.
//// Only the owning transport actor may settle them.

import albedo_ext_mcp/client_protocol.{type Era, Modern}
import albedo_ext_mcp/operation_receipt
import albedo_sdk/release_operations
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/option.{type Option, Some}

type Held {
  Held(lease: release_operations.Lease, streaming: Bool, confirmed: Bool)
}

pub opaque type Holds {
  Holds(Dict(Int, Held))
}

pub fn new() -> Holds {
  Holds(dict.new())
}

pub fn admit(run: fn(release_operations.Lease) -> a, reject: fn() -> a) -> a {
  case release_operations.acquire("mcp-stream") {
    Ok(lease) -> run(lease)
    Error(_) -> reject()
  }
}

pub fn add(
  holds: Holds,
  id: Int,
  lease: release_operations.Lease,
  streaming: Bool,
) -> Holds {
  let Holds(leases) = holds
  Holds(dict.insert(leases, id, Held(lease, streaming, False)))
}

pub fn finish(holds: Holds, id: Int, confirmed: Bool) -> Holds {
  let Holds(leases) = holds
  case dict.get(leases, id) {
    Error(_) -> holds
    Ok(operation) -> {
      release_operations.finish(operation.lease, confirmed)
      Holds(dict.delete(leases, id))
    }
  }
}

pub fn stream_ended(holds: Holds, id: Int, closed: Bool) -> Holds {
  let Holds(leases) = holds
  let confirmed = case dict.get(leases, id) {
    Ok(operation) -> operation.confirmed && closed
    Error(_) -> False
  }
  finish(holds, id, confirmed)
}

pub fn response(
  holds: Holds,
  id: Int,
  outcome: Result(Dynamic, failure),
  era: Option(Era),
) -> Holds {
  let modern = case era {
    Some(Modern(_)) -> True
    _ -> False
  }
  let confirmed = operation_receipt.confirmed(outcome, modern)
  let Holds(leases) = holds
  case dict.get(leases, id) {
    Ok(operation) if operation.streaming ->
      Holds(dict.insert(leases, id, Held(..operation, confirmed:)))
    Ok(_) -> finish(holds, id, confirmed)
    Error(_) -> holds
  }
}

pub fn shut(holds: Holds) -> Nil {
  let Holds(leases) = holds
  dict.each(leases, fn(_, operation) {
    release_operations.finish(operation.lease, False)
  })
}
