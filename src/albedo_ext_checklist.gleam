//// The checklist extension directory's constructors, which the extension
//// registry installs (`albedo/harness/extensions`). The registry imports
//// only this module, so the directory can become the package
//// `albedo_ext_checklist` with the same top module.

import albedo/harness/extensions/checklist/extension as checklist
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  checklist.extension()
}
