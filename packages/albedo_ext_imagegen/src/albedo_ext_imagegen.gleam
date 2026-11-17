//// The imagegen extension's top module. It exports the constructors the
//// extension registry (`albedo/harness/extensions`) installs, and the
//// registry imports only this module.

import albedo/harness/extensions/imagegen/extension as imagegen
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  imagegen.extension()
}
