//// The github_copilot extension directory's constructors, which the extension
//// registry installs (`albedo/harness/extensions`). The registry imports
//// only this module, so the directory can become the package
//// `albedo_ext_github_copilot` with the same top module.

import albedo/harness/extensions/github_copilot/extension as github_copilot
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  github_copilot.extension()
}
