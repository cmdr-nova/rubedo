//// The SDK's unit tests live beside the modules they check: under
//// `test/albedo_sdk/`, or `test/albedo/harness/sdk/` for a module that still
//// has its old name. Tests that need albedo's core, such as a store with
//// core's tables or the host's installed resources, stay in albedo's own
//// `test/`.

import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}
