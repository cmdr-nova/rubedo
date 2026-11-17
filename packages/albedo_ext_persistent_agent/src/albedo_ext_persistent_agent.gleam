//// The persistent_agent extension's top module. It exports the constructors the
//// extension registry (`albedo/harness/extensions`) installs, and the
//// registry imports only this module.

import albedo/harness/extensions/persistent_agent/extension as persistent_agent
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  persistent_agent.extension()
}
