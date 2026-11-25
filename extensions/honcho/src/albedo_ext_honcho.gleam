//// Cross-session memory for conversations enrolled with Honcho.

import albedo_ext_honcho/config
import albedo_ext_honcho/delivery
import albedo_sdk/capability
import albedo_sdk/extension

pub const uses = [capability.Selection, capability.History, capability.Sessions]

pub fn extension() -> extension.Extension {
  extension.Extension(
    "honcho",
    "Sync enrolled conversations with Honcho.",
    [],
    [extension.SettingsPlugin(config.declaration()), ..delivery.plugins()],
    fn(setup) { delivery.initialise(setup.storage) },
    tables: delivery.tables,
    uses:,
  )
}
