//// The run extension directory's constructors, which the extension
//// registry installs (`albedo/harness/extensions`). The registry imports
//// only this module, so the directory can become the package
//// `albedo_ext_run` with the same top module.

import albedo/harness/extensions/run/extension as run
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  run.extension()
}
