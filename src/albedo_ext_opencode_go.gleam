//// The opencode_go extension directory's constructors, which the extension
//// registry installs (`albedo/harness/extensions`). The registry imports
//// only this module, so the directory can become the package
//// `albedo_ext_opencode_go` with the same top module.

import albedo/harness/extensions/opencode_go/extension as opencode_go
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  opencode_go.extension()
}
