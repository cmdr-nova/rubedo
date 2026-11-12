//// A sealed build caches extension declarations. Sign-in servers that a test
//// or a developer overrides through the environment must still be read when
//// a sign-in starts, not when the cache was written.

import albedo/harness/extensions
import albedo/harness/sdk/extension
import albedo/harness/sdk/oauth
import gleam/list
import gleam/result

pub fn cached_device_sign_ins_read_overrides_at_start_test() -> Nil {
  use endpoint <- with_overrides
  set_env("COPILOT_GITHUB_WEB", "http://write-time.invalid")
  set_env("OPENCODE_CONSOLE_SERVER", "http://write-time.invalid")
  let assert Ok(config) = write_and_read()
  set_env("COPILOT_GITHUB_WEB", endpoint)
  set_env("OPENCODE_CONSOLE_SERVER", endpoint)
  let copilot = start_error(config, "github-copilot")
  let opencode = start_error(config, "opencode-go")
  assert copilot == Ok("could not reach 127.0.0.1")
  assert opencode == Ok("could not reach 127.0.0.1")
}

/// The error the cached extension's device sign-in starts with.
fn start_error(config: extensions.Config, name: String) -> Result(String, Nil) {
  use found <- result.try(
    list.find(config.extensions, fn(declared) { declared.name == name }),
  )
  use start <- result.try(
    list.find_map(found.plugins, fn(plugin) {
      case plugin {
        extension.LoginPlugin(oauth.Login(callback: oauth.Device(start), ..)) ->
          Ok(start)
        _ -> Error(Nil)
      }
    }),
  )
  case start() {
    Error(reason) -> Ok(reason)
    Ok(_) -> Error(Nil)
  }
}

@external(erlang, "albedo_extension_cache_test_support", "write_and_read")
fn write_and_read() -> Result(extensions.Config, String)

@external(erlang, "albedo_extension_cache_test_support", "set_env")
fn set_env(name: String, value: String) -> Nil

@external(erlang, "albedo_extension_cache_test_support", "with_overrides")
fn with_overrides(body: fn(String) -> Nil) -> Nil

@external(erlang, "albedo_extension_cache_test_support", "restores_after_exception")
pub fn overrides_are_restored_after_an_assertion_failure_test() -> Nil
