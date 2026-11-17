//// Default extension wiring for standalone kernel tests.

import albedo/harness/extensions/work/ledger as work
import albedo/harness/extensions/work/rpc
import albedo/harness/kernel as python
import albedo/harness/sdk/rpc as harness_rpc
import albedo/harness/sdk/storage
import albedo/harness/sdk/store
import albedo/harness/worktree
import gleam/result

pub fn local(
  ledger: store.Store,
  cwd: String,
) -> Result(python.Kernel, python.Error) {
  let scope = storage.new(ledger, "work", work.tables)
  use _ <- result.try(
    work.initialise(scope) |> result.map_error(python.Unavailable),
  )
  python.local_with_plugins(
    ledger,
    cwd,
    fn(method, args) {
      rpc.handle(scope, worktree.origins(), cwd, method, args)
      |> harness_rpc.reply
    },
    ["run", "work"],
  )
}
