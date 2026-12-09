//// Host operating-system scoping for platform-specific extensions.

import albedo_env
import gleam/list
import gleam/option.{type Option, None, Some}

/// A host operating system a platform-scoped extension can target.
pub type Platform {
  MacOS
  Linux
}

/// Maps OTP's OS identity to a recognized `Platform`, or `None` on other
/// operating systems.
pub fn from_os(os: albedo_env.OsFamily) -> Option(Platform) {
  case os {
    albedo_env.Unix("darwin") -> Some(MacOS)
    albedo_env.Unix("linux") -> Some(Linux)
    _ -> None
  }
}

/// The host operating system this VM runs on.
pub fn current() -> Option(Platform) {
  from_os(albedo_env.os_type())
}

/// Whether `declared` platform constraints admit `host`. No constraint admits
/// every platform; when one or more constraints are declared, every constraint
/// must include `host`.
pub fn allows(declared: List(List(Platform)), host: Option(Platform)) -> Bool {
  case declared, host {
    [], _ -> True
    _, None -> False
    constraints, Some(platform) ->
      list.all(constraints, list.contains(_, platform))
  }
}

/// Human-readable label for a platform.
pub fn name(platform: Platform) -> String {
  case platform {
    MacOS -> "macOS"
    Linux -> "Linux"
  }
}
