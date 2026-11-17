//// The SDK's unit tests live under `test/albedo/harness/sdk/`, beside the
//// modules they check. Tests that need albedo's core, such as a store with
//// core's tables or the host's installed resources, stay in albedo's own
//// `test/`.

import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}
