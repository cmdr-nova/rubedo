import albedo_ext_artifacts/frame
import albedo_ext_artifacts/ledger
import gleam/bit_array
import gleam/string
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn bridge_follows_the_whole_head_opening_tag_test() -> Nil {
  let artifact =
    ledger.Artifact("id", "key", "title", 1, 1, "index.html", "", "", 0, 0, 0)
  let opening = "<!doctype html><html><head data-single='>' data-double=\">\">"
  let page = opening <> "<script>window.example=1</script></head></html>"
  let assert Ok(injected) =
    frame.inject(<<page:utf8>>, "/* bridge */", artifact, 1, False, "{}")
    |> bit_array.to_string
  assert string.starts_with(injected, opening <> "<script>window.__albedo=")
}
