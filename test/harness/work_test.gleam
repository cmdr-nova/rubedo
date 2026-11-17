//// Concurrent revision updates must have exactly one winner.
//// Two writes at one revision force the race that E2E cannot reliably order.

import albedo/daemon/core_store
import albedo/harness/extensions/work/ledger as work
import albedo/harness/sdk/storage
import albedo/harness/sdk/store
import albedo/harness/worktree
import gleam/erlang/process
import gleam/option.{None}

pub fn only_one_concurrent_edit_wins_test() -> Nil {
  let assert Ok(ledger) = store.start(":memory:", "", core_store.tables())
  let scope = storage.new(ledger, "work", work.tables)
  let assert Ok(_) = work.initialise(scope)
  let assert Ok(item) =
    work.create(scope, worktree.origins(), "/cwd", "original", "", None)
  let reply = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      process.send(
        reply,
        work.update(
          scope,
          worktree.origins(),
          "/cwd",
          work.Item(..item, title: "human"),
        ),
      )
    })
  let _ =
    process.spawn_unlinked(fn() {
      process.send(
        reply,
        work.update(
          scope,
          worktree.origins(),
          "/cwd",
          work.Item(..item, title: "agent"),
        ),
      )
    })
  let assert Ok(a) = process.receive(reply, 5000)
  let assert Ok(b) = process.receive(reply, 5000)
  case a, b {
    Ok(_), Error(work.Conflict) | Error(work.Conflict), Ok(_) -> Nil
    _, _ -> panic as "exactly one edit must win"
  }
  store.close(ledger)
}
