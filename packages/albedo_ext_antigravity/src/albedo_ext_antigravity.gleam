//// The antigravity extension's top module. It exports the constructors the
//// extension registry (`albedo/harness/extensions`) installs, and the
//// registry imports only this module.

import albedo/harness/extensions/antigravity/extension as antigravity
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  antigravity.extension()
}
