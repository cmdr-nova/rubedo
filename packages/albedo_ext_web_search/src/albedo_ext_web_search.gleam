//// The web_search extension's top module. It exports the constructors the
//// extension registry (`albedo/harness/extensions`) installs, and the
//// registry imports only this module.

import albedo/harness/extensions/web_search/extension as web_search
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  web_search.extension()
}
