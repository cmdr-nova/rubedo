//// The sign-in and message-cache unit tests use albedo's shared test helpers or
//// another extension, so they stay in albedo's `test/harness/`. The GitHub
//// Copilot end-to-end scenarios (`test/e2e/github_copilot_test.py`) cover the
//// extension through a daemon.

import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}
