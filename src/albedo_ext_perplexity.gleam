//// The perplexity extension directory's constructors, which the extension
//// registry installs (`albedo/harness/extensions`). The registry imports
//// only this module, so the directory can become the package
//// `albedo_ext_perplexity` with the same top module.

import albedo/harness/extensions/perplexity/extension as perplexity
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  perplexity.extension()
}
