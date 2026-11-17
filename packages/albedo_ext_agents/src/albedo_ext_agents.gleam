//// The agents extension's top module. It exports the constructors the
//// extension registry (`albedo/harness/extensions`) installs, and the
//// registry imports only this module.

import albedo/harness/extensions/agents/extension as agents
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  agents.extension()
}
