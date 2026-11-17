//// The memory extension directory's constructors, which the extension
//// registry installs (`albedo/harness/extensions`). The registry imports
//// only this module, so the directory can become the package
//// `albedo_ext_memory` with the same top module.

import albedo/harness/extensions/memory/extension as memory
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  memory.extension()
}
