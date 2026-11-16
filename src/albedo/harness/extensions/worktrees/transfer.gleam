import albedo/harness/sdk/transfer

pub fn adapter() -> transfer.Adapter {
  transfer.declare("worktrees", [], [
    transfer.Excluded(
      "worktrees",
      "worktree checkouts live under this daemon's home",
    ),
  ])
}
