//// Persona include resolution and canonical containment under workspace,
//// explicit, and personal (home) roots. Verifies `parser.edit` and `parser.load` across
//// missing `.albedo/personas` directories, lexical `../` escapes, `..` after
//// a symbolic link, leaf and intermediate symlinks escaping or bouncing
//// outside the root, and per-include remaining byte limits.

import albedo_bytes/ids
import albedo_ext_personas/parser
import albedo_file
import albedo_property
import albedo_sdk/personas as ledger
import gleam/dynamic.{type Dynamic}
import gleam/option.{None}
import gleam/string
import gleeunit
import qcheck

pub fn main() -> Nil {
  gleeunit.main()
}

type IncludeKind {
  ValidBlock
  ValidNested
  ValidWorkspaceRootFile
  ValidInternalDirLink
  ValidInternalFileLink
  LocalFileInPersonasDir
  ExactLimitInclude
  OverLimitInclude
  EscapeDotDot
  EscapeDeepDotDot
  EscapeViaBlocksDotDot
  LeafSymlinkRelOutside
  LeafSymlinkAbsOutside
  DirSymlinkOutside
  OutAndBackRelSymlink
  OutAndBackAbsSymlink
}

type Scenario {
  Scenario(
    personas_exists: Bool,
    ws_via_link: Bool,
    use_load: Bool,
    body_size: Int,
    include_kind: IncludeKind,
  )
}

pub fn parser_include_containment_property_test() -> Nil {
  use scenario <- albedo_property.run(120, scenario_generator())
  use scratch <- with_scratch
  let ws = albedo_file.join(scratch, "ws")
  let ws_link = albedo_file.join(scratch, "ws-link")
  let outside = albedo_file.join(scratch, "outside")
  let albedo_dir = albedo_file.join(ws, ".albedo")
  let personas_dir = albedo_file.join(albedo_dir, "personas")
  let blocks_dir = albedo_file.join(albedo_dir, "persona-blocks")
  let nested_dir = albedo_file.join(blocks_dir, "sub")

  assert albedo_file.ensure_directory(nested_dir) == Ok(Nil)
  assert albedo_file.ensure_directory(outside) == Ok(Nil)
  link_must_succeed("ws", ws_link)

  case scenario.personas_exists {
    True -> {
      assert albedo_file.ensure_directory(personas_dir) == Ok(Nil)
      assert albedo_file.write(albedo_file.join(personas_dir, "local.md"), <<
          "Local block.",
        >>)
        == Ok(Nil)
    }
    False -> Nil
  }

  let outside_secret = albedo_file.join(outside, "secret.md")
  let outside_direct = albedo_file.join(scratch, "outside-secret.md")
  let outside_back = albedo_file.join(outside, "back")
  assert albedo_file.write(outside_secret, <<"TOP SECRET">>) == Ok(Nil)
  assert albedo_file.write(outside_direct, <<"ROOT SECRET">>) == Ok(Nil)
  link_must_succeed("../ws/.albedo/persona-blocks", outside_back)

  let block_file = albedo_file.join(blocks_dir, "block.md")
  let nested_file = albedo_file.join(nested_dir, "nested.md")
  let root_doc = albedo_file.join(ws, "root-doc.md")
  assert albedo_file.write(block_file, <<"Block instruction.">>) == Ok(Nil)
  assert albedo_file.write(nested_file, <<"Nested instruction.">>) == Ok(Nil)
  assert albedo_file.write(root_doc, <<"Root instruction.">>) == Ok(Nil)

  // Internal symlinks that remain inside canonical workspace
  link_must_succeed("persona-blocks", albedo_file.join(albedo_dir, "in-link"))
  link_must_succeed("block.md", albedo_file.join(blocks_dir, "in-file.md"))

  // Symlinks that escape or bounce outside canonical workspace
  link_must_succeed(
    "../../../outside-secret.md",
    albedo_file.join(blocks_dir, "leaf-rel-out.md"),
  )
  link_must_succeed(
    outside_secret,
    albedo_file.join(blocks_dir, "leaf-abs-out.md"),
  )
  link_must_succeed(outside, albedo_file.join(blocks_dir, "dir-out"))
  link_must_succeed(
    "../../../outside/back",
    albedo_file.join(blocks_dir, "hop-rel"),
  )
  link_must_succeed(outside_back, albedo_file.join(blocks_dir, "hop-abs"))

  // Write exact/over limit payloads only when exercised to keep property runs fast.
  let allowed = parser.max_file_bytes - scenario.body_size - 2
  let exact_payload = string.repeat("a", allowed)
  case scenario.include_kind {
    ExactLimitInclude -> {
      assert albedo_file.write(albedo_file.join(blocks_dir, "exact.md"), <<
          exact_payload:utf8,
        >>)
        == Ok(Nil)
    }
    OverLimitInclude -> {
      let over_payload = string.repeat("b", allowed + 1)
      assert albedo_file.write(albedo_file.join(blocks_dir, "over.md"), <<
          over_payload:utf8,
        >>)
        == Ok(Nil)
    }
    _ -> Nil
  }

  let workspace = case scenario.ws_via_link {
    True -> ws_link
    False -> ws
  }
  let source = albedo_file.join(workspace, ".albedo/personas/draft.md")
  let body = string.repeat("x", scenario.body_size)
  let include = include_path(scenario.include_kind)

  let outcome = case scenario.use_load && scenario.personas_exists {
    True -> {
      let markdown =
        "---\nname: Draft\nincludes:\n  - " <> include <> "\n---\n" <> body
      assert albedo_file.write(source, <<markdown:utf8>>) == Ok(Nil)
      parser.load(albedo_file.join(scratch, "home"), workspace, source)
    }
    False ->
      parser.edit(
        albedo_file.join(scratch, "home"),
        workspace,
        source,
        "draft",
        parser.Edit("Draft", "", None, None, body, [include], None),
      )
  }

  check_include(scenario, outcome, include, body, exact_payload)
}

fn check_include(
  scenario: Scenario,
  outcome: Result(ledger.Definition, String),
  include: String,
  body: String,
  exact_payload: String,
) -> Nil {
  case scenario.include_kind {
    ValidBlock -> assert_ok_contains(outcome, "Block instruction.", body)
    ValidNested -> assert_ok_contains(outcome, "Nested instruction.", body)
    ValidWorkspaceRootFile ->
      assert_ok_contains(outcome, "Root instruction.", body)
    ValidInternalDirLink ->
      assert_ok_contains(outcome, "Block instruction.", body)
    ValidInternalFileLink ->
      assert_ok_contains(outcome, "Block instruction.", body)
    ExactLimitInclude -> assert_ok_contains(outcome, exact_payload, body)
    LocalFileInPersonasDir ->
      case scenario.personas_exists {
        True -> assert_ok_contains(outcome, "Local block.", body)
        False -> {
          assert outcome
            == Error(
              "include " <> include <> ": persona source must be a regular file",
            )
        }
      }
    OverLimitInclude -> {
      let assert Error(err) = outcome
      assert string.contains(err, "exceeds")
    }
    EscapeDotDot
    | EscapeDeepDotDot
    | EscapeViaBlocksDotDot
    | LeafSymlinkRelOutside
    | LeafSymlinkAbsOutside
    | DirSymlinkOutside
    | OutAndBackRelSymlink
    | OutAndBackAbsSymlink -> {
      assert outcome
        == Error("include " <> include <> ": include escapes persona root")
    }
  }
}

pub fn missing_personas_dir_with_escaping_albedo_symlink_is_rejected_test() -> Nil {
  use scratch <- with_scratch
  let home = albedo_file.join(scratch, "home")
  let ws = albedo_file.join(scratch, "ws")
  let outside = albedo_file.join(scratch, "outside")
  assert albedo_file.ensure_directory(ws) == Ok(Nil)
  assert albedo_file.ensure_directory(outside) == Ok(Nil)
  assert albedo_file.write(albedo_file.join(ws, "root.md"), <<"Inside">>)
    == Ok(Nil)
  assert albedo_file.write(albedo_file.join(outside, "secret.md"), <<"Outside">>)
    == Ok(Nil)

  // `.albedo` points outside `ws`, while `.albedo/personas` does not exist.
  link_must_succeed(outside, albedo_file.join(ws, ".albedo"))
  let source = albedo_file.join(ws, ".albedo/personas/draft.md")

  assert parser.edit(
      home,
      ws,
      source,
      "draft",
      parser.Edit("Draft", "", None, None, "Body", ["../secret.md"], None),
    )
    == Error("include ../secret.md: include escapes persona root")
  // `../../root.md` climbs back out through `.albedo`, a link, so it does
  // not name the workspace's own `root.md` and is refused.
  let assert Error(_) =
    parser.edit(
      home,
      ws,
      source,
      "draft",
      parser.Edit("Draft", "", None, None, "Body", ["../../root.md"], None),
    )

  // `.albedo` as a regular file instead of a directory must fail cleanly.
  let ws2 = albedo_file.join(scratch, "ws2")
  assert albedo_file.ensure_directory(ws2) == Ok(Nil)
  assert albedo_file.write(albedo_file.join(ws2, ".albedo"), <<"not a dir">>)
    == Ok(Nil)
  let source2 = albedo_file.join(ws2, ".albedo/personas/draft.md")
  let assert Error(_) =
    parser.edit(
      home,
      ws2,
      source2,
      "draft",
      parser.Edit("Draft", "", None, None, "Body", ["../other.md"], None),
    )
  Nil
}

pub fn explicit_import_outside_workspace_and_global_scope_contain_includes_test() -> Nil {
  use scratch <- with_scratch
  let ws = albedo_file.join(scratch, "ws")
  let explicit = albedo_file.join(scratch, "explicit")
  let home = albedo_file.join(scratch, "home")
  let global_personas = albedo_file.join(home, "personas")
  let outside = albedo_file.join(scratch, "outside")
  assert albedo_file.ensure_directory(ws) == Ok(Nil)
  assert albedo_file.ensure_directory(explicit) == Ok(Nil)
  assert albedo_file.ensure_directory(outside) == Ok(Nil)
  assert albedo_file.write(albedo_file.join(explicit, "block.md"), <<"OK">>)
    == Ok(Nil)
  assert albedo_file.write(albedo_file.join(ws, "ws-block.md"), <<"WS">>)
    == Ok(Nil)
  assert albedo_file.write(albedo_file.join(outside, "secret.md"), <<"NO">>)
    == Ok(Nil)
  link_must_succeed(
    "../outside/secret.md",
    albedo_file.join(explicit, "leaf-out.md"),
  )

  let explicit_source = albedo_file.join(explicit, "custom.md")
  assert albedo_file.write(explicit_source, <<"Body">>) == Ok(Nil)
  let assert Ok(def) =
    parser.edit(
      home,
      ws,
      explicit_source,
      "custom",
      parser.Edit("Custom", "", None, None, "Body", ["block.md"], None),
    )
  assert def.instructions == "OK\n\nBody"
  assert parser.edit(
      home,
      ws,
      explicit_source,
      "custom",
      parser.Edit("Custom", "", None, None, "Body", ["../ws/ws-block.md"], None),
    )
    == Error("include ../ws/ws-block.md: include escapes persona root")
  assert parser.edit(
      home,
      ws,
      explicit_source,
      "custom",
      parser.Edit("Custom", "", None, None, "Body", ["leaf-out.md"], None),
    )
    == Error("include leaf-out.md: include escapes persona root")

  // Global persona before `$ALBEDO_HOME/personas` exists
  let global_source = albedo_file.join(global_personas, "global.md")
  assert parser.edit(
      home,
      "",
      global_source,
      "global",
      parser.Edit("Global", "", None, None, "Body", ["shared.md"], None),
    )
    == Error("include shared.md: persona source must be a regular file")

  // Global persona after `$ALBEDO_HOME/personas` exists
  assert albedo_file.ensure_directory(global_personas) == Ok(Nil)
  assert albedo_file.write(albedo_file.join(global_personas, "shared.md"), <<
      "Shared",
    >>)
    == Ok(Nil)
  link_must_succeed(
    "../../outside/secret.md",
    albedo_file.join(global_personas, "out-link.md"),
  )
  let assert Ok(global_def) =
    parser.edit(
      home,
      "",
      global_source,
      "global",
      parser.Edit("Global", "", None, None, "Body", ["shared.md"], None),
    )
  assert global_def.instructions == "Shared\n\nBody"
  assert parser.edit(
      home,
      "",
      global_source,
      "global",
      parser.Edit(
        "Global",
        "",
        None,
        None,
        "Body",
        ["../../outside/secret.md"],
        None,
      ),
    )
    == Error("include ../../outside/secret.md: include escapes persona root")
  // A personal persona reaches blocks elsewhere under its home.
  assert albedo_file.ensure_directory(albedo_file.join(home, "persona-blocks"))
    == Ok(Nil)
  assert albedo_file.write(albedo_file.join(home, "persona-blocks/block.md"), <<
      "Home block",
    >>)
    == Ok(Nil)
  let assert Ok(home_def) =
    parser.edit(
      home,
      "",
      global_source,
      "global",
      parser.Edit(
        "Global",
        "",
        None,
        None,
        "Body",
        ["../persona-blocks/block.md"],
        None,
      ),
    )
  assert home_def.instructions == "Home block\n\nBody"
  assert parser.edit(
      home,
      "",
      global_source,
      "global",
      parser.Edit("Global", "", None, None, "Body", ["out-link.md"], None),
    )
    == Error("include out-link.md: include escapes persona root")
}

fn assert_ok_contains(
  outcome: Result(ledger.Definition, String),
  expected_include: String,
  body: String,
) -> Nil {
  let assert Ok(definition) = outcome
  assert definition.instructions == expected_include <> "\n\n" <> body
}

fn include_path(kind: IncludeKind) -> String {
  case kind {
    ValidBlock -> "../persona-blocks/block.md"
    ValidNested -> "../persona-blocks/sub/nested.md"
    ValidWorkspaceRootFile -> "../../root-doc.md"
    ValidInternalDirLink -> "../in-link/block.md"
    ValidInternalFileLink -> "../persona-blocks/in-file.md"
    LocalFileInPersonasDir -> "local.md"
    ExactLimitInclude -> "../persona-blocks/exact.md"
    OverLimitInclude -> "../persona-blocks/over.md"
    EscapeDotDot -> "../../../outside-secret.md"
    EscapeDeepDotDot -> "../../../../outside-secret.md"
    EscapeViaBlocksDotDot -> "../persona-blocks/../../../outside-secret.md"
    LeafSymlinkRelOutside -> "../persona-blocks/leaf-rel-out.md"
    LeafSymlinkAbsOutside -> "../persona-blocks/leaf-abs-out.md"
    DirSymlinkOutside -> "../persona-blocks/dir-out/secret.md"
    OutAndBackRelSymlink -> "../persona-blocks/hop-rel/block.md"
    OutAndBackAbsSymlink -> "../persona-blocks/hop-abs/block.md"
  }
}

fn scenario_generator() -> qcheck.Generator(Scenario) {
  let kind_gen =
    qcheck.from_generators(qcheck.return(ValidBlock), [
      qcheck.return(ValidNested),
      qcheck.return(ValidWorkspaceRootFile),
      qcheck.return(ValidInternalDirLink),
      qcheck.return(ValidInternalFileLink),
      qcheck.return(LocalFileInPersonasDir),
      qcheck.return(ExactLimitInclude),
      qcheck.return(OverLimitInclude),
      qcheck.return(EscapeDotDot),
      qcheck.return(EscapeDeepDotDot),
      qcheck.return(EscapeViaBlocksDotDot),
      qcheck.return(LeafSymlinkRelOutside),
      qcheck.return(LeafSymlinkAbsOutside),
      qcheck.return(DirSymlinkOutside),
      qcheck.return(OutAndBackRelSymlink),
      qcheck.return(OutAndBackAbsSymlink),
    ])
  let body_gen =
    qcheck.from_generators(qcheck.return(4), [
      qcheck.return(1024),
      qcheck.return(parser.max_file_bytes - 256),
    ])
  qcheck.map5(
    qcheck.bool(),
    qcheck.bool(),
    qcheck.bool(),
    body_gen,
    kind_gen,
    Scenario,
  )
}

fn with_scratch(run: fn(String) -> Nil) -> Nil {
  let root = "/tmp/albedo-personas-test-" <> ids.random_hex(16)
  assert albedo_file.ensure_directory(root) == Ok(Nil)
  run(root)
  let _ = albedo_file.delete_tree(root)
  Nil
}

fn link_must_succeed(target: String, link: String) -> Nil {
  let _ = make_symlink(target, link)
  assert albedo_file.read_link(link) == Ok(target)
}

@external(erlang, "file", "make_symlink")
fn make_symlink(target: String, link: String) -> Dynamic

/// One load composes from one checkout. The workspace is a link to checkout
/// `a`; it is retargeted to checkout `b` once the load has resolved its
/// root, and the persona still holds `a`'s source and include, never one of
/// `b`'s beside one of `a`'s.
pub fn a_load_reads_every_file_from_one_checkout_test() -> Nil {
  use scratch <- with_scratch
  let personas = ".albedo/personas"
  let write = fn(checkout, body, block) {
    let dir = albedo_file.join_all([scratch, checkout, personas])
    assert albedo_file.ensure_directory(dir) == Ok(Nil)
    let markdown = "---\nname: Pin\nincludes:\n  - block.md\n---\n" <> body
    assert albedo_file.write(albedo_file.join(dir, "pin.md"), <<markdown:utf8>>)
      == Ok(Nil)
    assert albedo_file.write(albedo_file.join(dir, "block.md"), <<block:utf8>>)
      == Ok(Nil)
  }
  write("a", "A body", "A block")
  write("b", "B body", "B block")
  let workspace = albedo_file.join(scratch, "ws")
  link_must_succeed(albedo_file.join(scratch, "a"), workspace)
  let retarget = fn() {
    albedo_file.delete(workspace)
    link_must_succeed(albedo_file.join(scratch, "b"), workspace)
  }
  let assert Ok(definition) =
    parser.load_racing(
      albedo_file.join(scratch, "home"),
      workspace,
      albedo_file.join_all([workspace, personas, "pin.md"]),
      retarget,
    )
  assert definition.instructions == "A block\n\nA body"
}

/// Regression: `ws/link/../rune.md`, with `link` a symbolic link to a
/// directory elsewhere, loaded `ws/rune.md`, though the OS resolves it to
/// `rune.md` beside the link's target. A `..` after a link is refused, in a
/// source path and in an include, whether the link leads out of the root or
/// stays inside it; a `..` after a real directory still folds.
pub fn dot_dot_after_a_symbolic_link_is_refused_test() -> Nil {
  use scratch <- with_scratch
  let home = albedo_file.join(scratch, "home")
  let ws = albedo_file.join(scratch, "ws")
  let write = fn(relative, text) {
    let path = albedo_file.join(scratch, relative)
    assert albedo_file.make_parent(path) == Ok(Nil)
    assert albedo_file.write(path, <<text:utf8>>) == Ok(Nil)
  }
  write("ws/rune.md", "Workspace rune")
  write("ws/block.md", "Workspace block")
  write("ws/a/block.md", "Inner block")
  write("ws/a/b/keep.md", "Keep")
  write("other/rune.md", "Other rune")
  write("other/sub/keep.md", "Keep")
  link_must_succeed(albedo_file.join(scratch, "other/sub"), ws <> "/link")
  link_must_succeed(albedo_file.join(ws, "a/b"), ws <> "/inner")

  let assert Error(_) = parser.load(home, ws, ws <> "/link/../rune.md")
  let assert Ok(real) = parser.load(home, ws, ws <> "/a/../rune.md")
  assert real.instructions == "Workspace rune"

  let source = albedo_file.join(ws, "draft.md")
  let compose = fn(include) {
    parser.edit(
      home,
      ws,
      source,
      "draft",
      parser.Edit("Draft", "", None, None, "Body", [include], None),
    )
  }
  let assert Error(_) = compose("inner/../block.md")
  let assert Error(_) = compose("link/../block.md")
  let assert Ok(folded) = compose("a/b/../block.md")
  assert folded.instructions == "Inner block\n\nBody"
}
