//// The lcm extension directory's constructors, which the extension
//// registry installs (`albedo/harness/extensions`). The registry imports
//// only this module, so the directory can become the package
//// `albedo_ext_lcm` with the same top module.

import albedo/harness/extensions/lcm/extension as lcm
import albedo/harness/extensions/lcm/memory as lcm_memory
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  lcm.extension()
}

pub fn memory_extension() -> extension.Extension {
  lcm_memory.extension()
}
