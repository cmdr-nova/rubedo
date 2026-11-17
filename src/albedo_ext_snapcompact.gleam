//// The snapcompact extension directory's constructors, which the extension
//// registry installs (`albedo/harness/extensions`). The registry imports
//// only this module, so the directory can become the package
//// `albedo_ext_snapcompact` with the same top module.

import albedo/harness/extensions/snapcompact/extension as snapcompact
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  snapcompact.extension()
}

pub fn memory() -> extension.Extension {
  snapcompact.memory()
}
