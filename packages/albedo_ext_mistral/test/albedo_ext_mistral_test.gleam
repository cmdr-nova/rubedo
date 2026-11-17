//// The sign-in unit test uses albedo's shared OAuth test helpers, so it stays in
//// albedo's `test/harness/`. The Mistral end-to-end scenarios
//// (`test/e2e/mistral_test.py`) cover the extension through a daemon.

import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}
