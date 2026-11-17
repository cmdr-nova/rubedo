//// The warm extension directory's constructors, which the extension
//// registry installs (`albedo/harness/extensions`). The registry imports
//// only this module, so the directory can become the package
//// `albedo_ext_warm` with the same top module.

import albedo/harness/extensions/warm/extension as warm
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  warm.extension()
}
