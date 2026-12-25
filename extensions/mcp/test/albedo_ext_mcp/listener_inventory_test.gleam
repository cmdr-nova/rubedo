import albedo_ext_mcp/leases
import albedo_ext_mcp/listener_inventory
import gleam/dict
import gleam/erlang/process
import gleam/list

pub fn mailbox_counts_include_stopping_workers_and_reported_buffers_test() -> Nil {
  let pid = process.self()
  let queued = process.new_subject()
  let buffers = dict.from_list([#(pid, #(3, 2))])
  let before = listener_inventory.counts([], [pid], leases.new(1), buffers)
  let assert Ok(messages) = list.key_find(before, "worker_mailbox_messages")
  process.send(queued, Nil)
  let counts = listener_inventory.counts([], [pid], leases.new(1), buffers)
  assert list.key_find(counts, "workers") == Ok(0)
  assert list.key_find(counts, "stopping_workers") == Ok(1)
  assert list.key_find(counts, "worker_mailbox_messages") == Ok(messages + 1)
  assert list.key_find(counts, "unreadable_worker_mailboxes") == Ok(0)
  assert list.key_find(counts, "reported_buffered_items") == Ok(3)
  assert list.key_find(counts, "reported_dropped_updates") == Ok(2)
  assert process.receive(queued, 100) == Ok(Nil)
}
