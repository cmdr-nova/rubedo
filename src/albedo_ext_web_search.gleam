//// The web_search extension directory's constructors, which the extension
//// registry installs (`albedo/harness/extensions`). The registry imports
//// only this module, so the directory can become the package
//// `albedo_ext_web_search` with the same top module.

import albedo/harness/extensions/web_search/extension as web_search
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  web_search.extension()
}
