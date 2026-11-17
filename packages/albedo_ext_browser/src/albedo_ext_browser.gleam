//// The browser extension's top module. It exports the constructors the
//// extension registry (`albedo/harness/extensions`) installs, and the
//// registry imports only this module.

import albedo/harness/extensions/browser/extension as browser
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  browser.extension()
}
