//// The antigravity extension's top module. It exports the constructors the
//// extension registry (`albedo/composition/extensions`) installs, and the
//// registry imports only this module.

import albedo_ext_antigravity/extension as antigravity
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  antigravity.extension()
}
