import albedo_ext_artifacts/frame
import albedo_ext_artifacts/ledger
import gleam/option.{None, Some}

pub fn pinned_address_keeps_reserved_characters_in_the_entry_path_test() -> Nil {
  let entry = "a folder/x?#λ%.html"
  let artifact =
    ledger.Artifact("id", "key", "title", 2, 2, entry, "", "", 0, 0, 0)
  let version = ledger.Version(1, entry, [], None, 0, 0)
  assert frame.address(artifact, Some(version))
    == "/frame/id.key/1/a%20folder/x%3F%23%CE%BB%25.html"
  assert frame.address(artifact, None) == "/frame/id.key/latest/"
}
