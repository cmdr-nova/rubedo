//// The personas extension's public constructor for the daemon registry.

import albedo_ext_personas/extension as personas
import albedo_sdk/extension

pub fn extension() -> extension.Extension {
  personas.extension()
}
