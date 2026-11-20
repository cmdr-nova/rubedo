//// The Mistral extension's tests live under `test/albedo_ext_mistral/`: key
//// selection, and the request and stream shapes of its wire. Sign-in uses
//// albedo's shared OAuth test helpers, so it stays in albedo's own tests.

import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}
