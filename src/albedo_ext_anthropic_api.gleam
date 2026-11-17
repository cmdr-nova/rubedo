//// The anthropic_api extension directory's constructors, which the extension
//// registry installs (`albedo/harness/extensions`). The registry imports
//// only this module, so the directory can become the package
//// `albedo_ext_anthropic_api` with the same top module.

import albedo/harness/extensions/anthropic_api/extension as anthropic_api
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  anthropic_api.extension()
}
