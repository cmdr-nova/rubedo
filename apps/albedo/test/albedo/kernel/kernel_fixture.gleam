//// Default extension wiring for standalone kernel tests.

import albedo/kernel as python
import albedo/workspace/worktree
import albedo_ext_work/generated/sql/ledger_sql
import albedo_ext_work/ledger as work
import albedo_ext_work/rpc
import albedo_sdk/rpc as harness_rpc
import albedo_sdk/storage
import albedo_sdk/store
import gleam/result

pub fn local(
  ledger: store.Store,
  cwd: String,
) -> Result(python.Kernel, python.Error) {
  let scope = storage.new(ledger, "work", work.tables)
  use _ <- result.try(
    storage.query(scope, ledger_sql.initialise_schema)
    |> result.map_error(python.Unavailable),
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
