import albedo/support/scratch
import albedo_ext_personas/catalog
import albedo_ext_personas/parser
import albedo_property
import albedo_sdk/compaction_prompt
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck

pub fn policy_export_is_importable_with_exact_text_and_null_defaults_test() -> Nil {
  use #(replace, count) <- albedo_property.run(
    8,
    qcheck.map2(
      qcheck.bool(),
      qcheck.from_generators(qcheck.return(32_765), [qcheck.bounded_int(1, 100)]),
      fn(replace, count) { #(replace, count) },
    ),
  )
  let root = scratch.directory("persona-compaction-")
  let mode = case replace {
    True -> compaction_prompt.ReplaceSystem
    False -> compaction_prompt.Augment
  }
  let policy =
    compaction_prompt.Policy(mode, "é\n" <> string.repeat("\u{0000}", count))
  let assert Ok(definition) =
    parser.edit(
      "",
      root,
      root <> "/guide.md",
      "guide",
      parser.Edit(
        "Guide",
        "",
        None,
        None,
        "main instructions",
        [],
        Some(policy),
      ),
    )
  let path = scratch.write(root, "guide.md", parser.export(definition))
  let assert Ok(imported) = parser.load("", root, path)
  assert imported.compaction == Some(policy)
  assert imported.instructions == definition.instructions
  list.each(["", "compaction: null\n"], fn(field) {
    let path =
      scratch.write(
        root,
        "guide.md",
        "---\n" <> field <> "---\nmain instructions",
      )
    let assert Ok(plain) = parser.load("", root, path)
    assert plain.compaction == None
  })
  scratch.cleanup(root)
}

pub fn malformed_policy_headers_reject_instead_of_overwriting_test() -> Nil {
  let root = scratch.directory("persona-compaction-invalid-")
  list.each(
    [
      "  mode: \"\"\n  mode: augment\n  instructions: valid\n",
      "  mode: augment\n  instructions: \"\"\n  instructions: valid\n",
      "  mode: augment\n  instructions: valid\n  extra: no\n",
      "  mode: replacement\n  instructions: valid\n",
      "  mode: augment\n  instructions: [not, text]\n",
    ],
    fn(fields) {
      let path =
        scratch.write(
          root,
          "guide.md",
          "---\ncompaction:\n" <> fields <> "---\nmain",
        )
      let result = parser.load("", root, path)
      let assert Error(_) = result
      Nil
    },
  )
  scratch.cleanup(root)
}

pub fn multi_file_export_above_256k_roundtrips_through_import_test() -> Nil {
  let root = scratch.directory("persona-multifile-roundtrip-")
  let part_one = string.repeat("a", 150_000)
  let part_two = string.repeat("b", 150_000)
  let _ = scratch.write(root, "part-one.md", part_one)
  let _ = scratch.write(root, "part-two.md", part_two)
  let source =
    scratch.write(
      root,
      "combined.md",
      "---\nname: Combined\nincludes:\n  - part-one.md\n  - part-two.md\n---\nTail.",
    )
  let assert Ok(definition) = parser.load("", root, source)
  assert catalog.validate(definition) == Ok(Nil)
  let exported = parser.export(definition)
  assert string.code_unit_size(exported) > 262_144
  assert string.code_unit_size(exported) <= parser.max_file_bytes
  let copy = scratch.write(root, "reimported.md", exported)
  let assert Ok(reimported) = parser.load("", root, copy)
  assert reimported.name == definition.name
  assert reimported.instructions == definition.instructions
  assert reimported.includes == []

  let oversized =
    scratch.write(
      root,
      "oversized.md",
      string.repeat("x", parser.max_file_bytes + 1),
    )
  let assert Error(_) = parser.load("", root, oversized)
  scratch.cleanup(root)
}
