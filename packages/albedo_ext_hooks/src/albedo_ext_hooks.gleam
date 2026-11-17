//// The hooks extension's top module. It exports the constructors the
//// extension registry (`albedo/harness/extensions`) installs, and the
//// registry imports only this module.

import albedo/harness/extensions/hooks/extension as hooks
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  hooks.extension()
}
