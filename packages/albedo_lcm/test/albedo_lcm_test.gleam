//// The strategy and its graph need a store with albedo's core tables, so
//// their unit tests stay in albedo's own `test/harness/` (`lcm_test`,
//// `lcm_preparation_test`), and the lcm and persistent-agent end-to-end
//// scenarios cover them through a daemon.

import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}
