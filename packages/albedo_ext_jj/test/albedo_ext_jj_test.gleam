//// Worktree detection needs a store with albedo's core tables, so its unit
//// test stays in albedo's `test/harness/worktree_vcs_test.gleam`, and the
//// worktrees end-to-end scenarios cover the extension through a daemon.

import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}
