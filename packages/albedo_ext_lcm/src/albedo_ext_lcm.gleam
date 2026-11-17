//// The lcm extension's top module. It exports the constructors the
//// extension registry (`albedo/harness/extensions`) installs, and the
//// registry imports only this module.

import albedo/harness/extensions/lcm/extension as lcm
import albedo/harness/extensions/lcm/memory as lcm_memory
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  lcm.extension()
}

pub fn memory_extension() -> extension.Extension {
  lcm_memory.extension()
}
