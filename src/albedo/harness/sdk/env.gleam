//// Process environment access for extensions.
////
//// Read a variable when it is needed, not when an extension is declared:
//// declarations are cached in sealed builds, so a value read there would be
//// frozen into the build.

/// The value of environment variable `name`, or `""` when it is unset.
@external(erlang, "albedo_sdk_env", "get")
pub fn get(name: String) -> String
