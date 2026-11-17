//// The jj extension directory's constructors, which the extension
//// registry installs (`albedo/harness/extensions`). The registry imports
//// only this module, so the directory can become the package
//// `albedo_ext_jj` with the same top module.

import albedo/harness/extensions/jj/extension as jj
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  jj.extension()
}
