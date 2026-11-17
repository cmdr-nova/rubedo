//// The colab extension directory's constructors, which the extension
//// registry installs (`albedo/harness/extensions`). The registry imports
//// only this module, so the directory can become the package
//// `albedo_ext_colab` with the same top module.

import albedo/harness/extensions/colab/extension as colab
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  colab.extension()
}
