//// The persistent_agent extension directory's constructors, which the extension
//// registry installs (`albedo/harness/extensions`). The registry imports
//// only this module, so the directory can become the package
//// `albedo_ext_persistent_agent` with the same top module.

import albedo/harness/extensions/persistent_agent/extension as persistent_agent
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  persistent_agent.extension()
}
