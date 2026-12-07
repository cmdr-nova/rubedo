//// The extension only declares the kernel's cua binding, which
//// test/harness/cua_plugin_test.py drives against a fake cua-driver.

import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}
