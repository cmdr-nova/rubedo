//// The strategy needs a store with albedo's core tables, so its unit tests
//// stay in albedo's own `test/harness/rolling_test.gleam`, and the rolling
//// and snapcompact end-to-end scenarios cover it through a daemon.

import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}
