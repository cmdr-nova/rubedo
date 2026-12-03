//// Core changes to session history and workspaces that extension-owned rows
//// follow. Each change reaches every declared extension's `FollowPlugin`,
//// quarantined ones included, inside the transaction that makes it.

import albedo_sdk/worktree
import gleam/list
import sqlight

pub type Context {
  Context(db: sqlight.Connection, origins: worktree.Origins)
}

pub type Change {
  /// `branch` was created with copies of `source`'s rows through
  /// `checkpoint`. `source_seqs` lists the copied source rows in order, and
  /// `branch_seqs` the branch's rows that hold their copies, in the same
  /// order, so the nth of each name one row.
  Forked(
    source: String,
    branch: String,
    checkpoint: Int,
    source_seqs: List(Int),
    branch_seqs: List(Int),
  )
  /// `session` lost every row after `keep_through`.
  Truncated(session: String, keep_through: Int)
  /// A managed worktree record was added. Origin reads now see it.
  WorktreeCreated
  /// A worktree was removed. Records kept for its `workspace` or its `path`
  /// now belong to `origin`, the checkout it was made from.
  WorktreeRemoved(workspace: String, path: String, origin: String)
}

/// Applies one change to the extension's rows on the caller's connection,
/// inside its transaction. An error rolls the whole change back. Ignore the
/// changes the extension keeps nothing for.
pub type Follower =
  fn(Context, Change) -> Result(Nil, String)

/// Run every follower in order, stopping at the first error.
pub fn apply(
  followers: List(Follower),
  context: Context,
  change: Change,
) -> Result(Nil, String) {
  list.try_each(followers, fn(follow) { follow(context, change) })
}
