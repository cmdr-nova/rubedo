//// Atomic cache writes must preserve bytes and restrict permissions.
//// Bedrock's map must keep unrelated values, including unknown JSON shapes.

import albedo/harness/extensions/bedrock/profiles
import albedo/harness/sdk/file
import gleam/bit_array
import gleam/dynamic/decode
import gleam/json

@external(erlang, "albedo_sdk_c_test_support", "home")
fn home(run: fn(String) -> Nil) -> Nil

@external(erlang, "albedo_sdk_c_test_support", "mode")
fn mode(path: String) -> Int

pub fn atomic_file_write_roundtrips_with_private_mode_test() -> Nil {
  home(fn(home) {
    assert file.home_read(home, "missing") == Error(Nil)
    assert file.read(home <> "/missing") == Error(Nil)
    assert file.home_write(home, "cache", "héllo\n") == Ok(Nil)
    assert file.home_read(home, "cache") == Ok(bit_array.from_string("héllo\n"))
    assert file.read(home <> "/cache") == Ok(bit_array.from_string("héllo\n"))
    assert mode(home <> "/cache") == 384
    assert file.home_write(home, "cache", "replacement") == Ok(Nil)
    assert file.home_read(home, "cache")
      == Ok(bit_array.from_string("replacement"))
    assert mode(home <> "/cache") == 384
  })
}

pub fn bedrock_cache_preserves_entries_and_ignores_non_objects_test() -> Nil {
  home(fn(home) {
    let name = "bedrock-inference-profiles.json"
    assert file.home_write(home, name, "[]") == Ok(Nil)
    assert profiles.saved(home, "first") == Error(Nil)
    profiles.save(home, "first", "model-one")
    profiles.save(home, "second", "model-two")
    assert profiles.saved(home, "first") == Ok("model-one")
    assert profiles.saved(home, "second") == Ok("model-two")
    assert mode(home <> "/" <> name) == 384
    assert file.home_write(
        home,
        name,
        "{\"unknown\":{\"nested\":[1,true,null]}}",
      )
      == Ok(Nil)
    profiles.save(home, "new", "model")
    let assert Ok(bytes) = file.home_read(home, name)
    assert json.parse_bits(bytes, decode.dynamic)
      == json.parse(
        "{\"unknown\":{\"nested\":[1,true,null]},\"new\":\"model\"}",
        decode.dynamic,
      )
  })
}

pub fn unreadable_existing_cache_is_not_replaced_test() -> Nil {
  use home <- home
  unreadable_cache(home)
}

@external(erlang, "albedo_sdk_c_test_support", "unreadable_cache")
fn unreadable_cache(home: String) -> Nil

pub fn codex_migrates_legacy_unicode_home_cache_test() -> Nil {
  use home <- home
  codex_legacy(home)
}

@external(erlang, "albedo_sdk_c_test_support", "codex_legacy")
fn codex_legacy(home: String) -> Nil

pub fn failed_atomic_replacement_preserves_destination_test() -> Nil {
  use home <- home
  failed_write(home)
}

@external(erlang, "albedo_sdk_c_test_support", "failed_write")
fn failed_write(home: String) -> Nil

// Range reads count bytes, including partial UTF-8 and exact EOF boundaries.
pub fn bounded_read_byte_ranges_test() -> Nil {
  use home <- home
  assert file.home_write(home, "bytes", "aéz") == Ok(Nil)
  let path = home <> "/bytes"
  assert file.read_prefix(path, 2) == Ok(<<97, 195>>)
  assert file.read_range(path, 1, 2) == Ok(<<195, 169>>)
  assert file.read_range(path, 3, 65_536) == Ok(bit_array.from_string("z"))
  assert file.read_range(path, 4, 10) == Ok(<<>>)
  assert file.read_range(path, 100, 10) == Ok(<<>>)
  assert file.read_range(path, 0, 0) == Ok(<<>>)
  assert file.read_range(path, -1, 1) == Error(file.InvalidRange)
  assert file.read_range(path, 0, -1) == Error(file.InvalidRange)
  assert file.read_prefix(path <> "/missing", 10) == Error(file.Unavailable)
  assert file.read_prefix(home, 10) == Error(file.Unavailable)
}
