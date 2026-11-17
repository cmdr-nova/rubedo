//// The opencode_zen extension directory's constructors, which the extension
//// registry installs (`albedo/harness/extensions`). The registry imports
//// only this module, so the directory can become the package
//// `albedo_ext_opencode_zen` with the same top module.

import albedo/harness/extensions/opencode_zen/extension as opencode_zen
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  opencode_zen.extension()
}
