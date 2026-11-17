//// The mcp extension directory's constructors, which the extension
//// registry installs (`albedo/harness/extensions`). The registry imports
//// only this module, so the directory can become the package
//// `albedo_ext_mcp` with the same top module.

import albedo/harness/extensions/mcp/extension as mcp
import albedo_sdk/extension

pub fn configured_extension() -> extension.Extension {
  mcp.configured_extension()
}

pub fn editor_extension() -> extension.Extension {
  mcp.editor_extension()
}
