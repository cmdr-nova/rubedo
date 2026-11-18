//// The links extension's top module. It exports the constructors the
//// extension registry (`albedo/composition/extensions`) installs, and the
//// registry imports only this module.

import albedo_ext_links/extension as links
import albedo_sdk/extension

import albedo_sdk/worktree.{type Origins}

pub fn extension(origins: Origins) -> extension.Extension {
  links.extension(origins)
}
