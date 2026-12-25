//// Count manager-owned listener workers and their last observed local buffers.
//// Mailboxes include control/timer messages, not only notifications.

import albedo_ext_mcp/leases.{type Leases}
import albedo_process
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Pid}
import gleam/list

pub type Sampler =
  fn() -> Result(List(#(String, Int)), String)

pub fn counts(
  workers: List(Pid),
  stopping: List(Pid),
  leases: Leases,
  buffers: Dict(Pid, #(Int, Int)),
) -> List(#(String, Int)) {
  let all = list.append(workers, stopping)
  let #(messages, unknown, pending, dropped) =
    list.fold(all, #(0, 0, 0, 0), fn(total, pid) {
      let #(messages, unknown) = case albedo_process.mailbox_size(pid) {
        Ok(n) -> #(total.0 + n, total.1)
        Error(_) -> #(total.0, total.1 + 1)
      }
      let #(pending, dropped) = case dict.get(buffers, pid) {
        Ok(value) -> value
        Error(Nil) -> #(0, 0)
      }
      #(messages, unknown, total.2 + pending, total.3 + dropped)
    })
  let #(held, waiting) = leases.counts(leases)
  [
    #("workers", list.length(workers)),
    #("stopping_workers", list.length(stopping)),
    #("network_leases", held),
    #("network_waiters", waiting),
    #("worker_mailbox_messages", messages),
    #("unreadable_worker_mailboxes", unknown),
    #("reported_buffered_items", pending),
    #("reported_dropped_updates", dropped),
  ]
}
