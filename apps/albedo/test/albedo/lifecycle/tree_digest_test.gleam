//// The build identity hashes every application's `ebin` and `priv` in the
//// build output (build_identity.applications_digest): the CLI compares it
//// with the daemon's to decide whether a daemon runs this build. Generated
//// trees check what the identity promises beyond the shared fixture
//// (build_digest_test, which Go checks too):
////
//// - the order files were written in does not matter;
//// - changing a byte, adding, removing or renaming a file changes it, and
////   files outside `ebin` and `priv` (seals, cache sidecars) do not;
//// - a link is hashed as the file it names, under the link's own path;
//// - a file that cannot be read, or a link to nothing, gives no identity
////   ("") rather than one of part of the tree.
////
//// The path and the bytes of each file are hashed back to back, so moving
//// bytes from a file's content into its name can keep the digest ({"a":
//// "bc"} and {"ab": "c"}). Build outputs never differ that way, and the
//// scheme is shared with the CLI, so renames here keep the name's length.

import albedo/lifecycle/build_identity
import albedo/support/scratch
import albedo_file
import albedo_property
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/string
import qcheck

@external(erlang, "file", "make_symlink")
fn make_symlink(target: String, link: String) -> Dynamic

@external(erlang, "file", "change_mode")
fn change_mode(path: String, mode: Int) -> Dynamic

@external(erlang, "filename", "dirname")
fn dirname(path: String) -> String

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

/// A file below the build output: `app/area/name`, `area` being `ebin`,
/// `priv`, `priv/sub` or a directory the digest skips.
type File {
  File(app: String, area: String, name: String, bytes: BitArray)
}

fn file() -> qcheck.Generator(File) {
  let app =
    qcheck.from_generators(qcheck.return("albedo"), [qcheck.return("dep")])
  let area =
    qcheck.from_weighted_generators(#(3, qcheck.return("ebin")), [
      #(2, qcheck.return("priv")),
      #(1, qcheck.return("priv/sub")),
      #(1, qcheck.return("extensions-cache")),
    ])
  let name =
    qcheck.from_generators(qcheck.return("a.beam"), [
      qcheck.return("b.beam"),
      qcheck.return("c.py"),
    ])
  let bytes =
    qcheck.from_generators(qcheck.return(<<"one":utf8>>), [
      qcheck.return(<<"two":utf8>>),
      qcheck.return(<<>>),
      qcheck.return(<<0, 255>>),
    ])
  qcheck.map4(app, area, name, bytes, File)
}

/// Distinct paths, albedo's ebin first so the output is a build.
fn tree() -> qcheck.Generator(List(File)) {
  qcheck.generic_list(file(), qcheck.bounded_int(0, 8))
  |> qcheck.map(fn(files) {
    [File("albedo", "ebin", "albedo.app", <<"app":utf8>>), ..files]
    |> list.unique
    |> dedupe_paths([])
  })
}

fn dedupe_paths(files: List(File), seen: List(String)) -> List(File) {
  case files {
    [] -> []
    [one, ..rest] ->
      case list.contains(seen, path(one)) {
        True -> dedupe_paths(rest, seen)
        False -> [one, ..dedupe_paths(rest, [path(one), ..seen])]
      }
  }
}

fn path(file: File) -> String {
  file.app <> "/" <> file.area <> "/" <> file.name
}

/// Write `files` in order below a new output directory.
fn write(files: List(File)) -> String {
  let output = scratch.directory("runtime-workspace-") <> "/output"
  list.each(files, fn(file) {
    let assert Ok(Nil) =
      albedo_file.write_private(output <> "/" <> path(file), file.bytes)
  })
  output
}

fn digest(output: String) -> String {
  build_identity.tree_digest(output <> "/albedo")
}

type Change {
  Flip(index: Int)
  Add(File)
  Remove(index: Int)
  Rename(index: Int)
  Elsewhere(File)
}

fn change() -> qcheck.Generator(Change) {
  qcheck.from_generators(qcheck.map(qcheck.bounded_int(0, 8), Flip), [
    qcheck.map(file(), Add),
    qcheck.map(qcheck.bounded_int(1, 8), Remove),
    qcheck.map(qcheck.bounded_int(1, 8), Rename),
    qcheck.map(file(), fn(file) {
      Elsewhere(File(..file, area: "extensions-cache"))
    }),
  ])
}

/// The tree after `change`.
fn apply(files: List(File), change: Change) -> List(File) {
  let at = fn(index) { list.drop(files, index) |> list.first }
  case change {
    Flip(index) ->
      list.index_map(files, fn(file, position) {
        case position == index {
          True -> File(..file, bytes: <<file.bytes:bits, "!":utf8>>)
          False -> file
        }
      })
    Add(file) | Elsewhere(file) ->
      case path_is_free(files, file) {
        True -> list.append(files, [file])
        False -> files
      }
    Remove(index) ->
      case at(index) {
        Ok(removed) -> list.filter(files, fn(one) { one != removed })
        Error(Nil) -> files
      }
    Rename(index) -> rename_file(files, index)
  }
}

/// What the identity covers: the files in `ebin` and `priv` of every
/// directory that has an `ebin`, by path, with their bytes.
fn covered(files: List(File)) -> List(#(String, BitArray)) {
  let apps =
    list.filter_map(files, fn(file) {
      case file.area == "ebin" {
        True -> Ok(file.app)
        False -> Error(Nil)
      }
    })
  list.filter(files, fn(file) {
    file.area != "extensions-cache" && list.contains(apps, file.app)
  })
  |> list.map(fn(file) { #(path(file), file.bytes) })
  |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
}

pub fn the_digest_follows_the_tree_not_how_it_was_written_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let generated = qcheck.tuple2(tree(), change())
  albedo_property.run(150, generated, fn(generated) {
    let #(files, change) = generated
    let first = write(files)
    let reversed = write(list.reverse(files))
    let before = digest(first)
    assert string.length(before) == 64
    assert digest(reversed) == before
    let after = apply(files, change)
    let differs = covered(after) != covered(files)
    let changed = write(after)
    assert { digest(changed) != before } == differs
      as string.inspect(#(files, change))
    list.each([first, reversed, changed], fn(output) {
      let _ = del_dir_r(dirname(output))
      Nil
    })
  })
}

/// A link is hashed as the file it names, under its own path, and a tree
/// that cannot be read whole has no identity.
pub fn links_and_unreadable_files_test() -> Nil {
  let file = File("albedo", "priv", "helper.py", <<"print()":utf8>>)
  let copied =
    write([File("albedo", "ebin", "albedo.app", <<"app":utf8>>), file])
  let linked = write([File("albedo", "ebin", "albedo.app", <<"app":utf8>>)])
  let target = scratch.directory("runtime-workspace-") <> "/helper.py"
  let assert Ok(Nil) = albedo_file.write_private(target, file.bytes)
  albedo_file.ensure_parent(linked <> "/" <> path(file))
  let _ = make_symlink(target, linked <> "/" <> path(file))
  assert digest(linked) == digest(copied)
  assert digest(linked) != ""
  // A link to nothing.
  albedo_file.delete(target)
  assert digest(linked) == ""
  // A file that cannot be read.
  let _ = change_mode(copied <> "/" <> path(file), 0)
  assert digest(copied) == ""
  let _ = change_mode(copied <> "/" <> path(file), 0o600)
  assert digest(copied)
    == digest(
      write([
        File("albedo", "ebin", "albedo.app", <<"app":utf8>>),
        file,
      ]),
    )
  Nil
}

fn path_is_free(files: List(File), file: File) -> Bool {
  !list.any(files, fn(one) { path(one) == path(file) })
}

fn rename_file(files: List(File), index: Int) -> List(File) {
  case list.first(list.drop(files, index)) {
    // Same length, so no bytes move between name and content.
    Ok(renamed) -> {
      let moved = File(..renamed, name: string.replace(renamed.name, ".", "_"))
      case path_is_free(files, moved) {
        True ->
          list.map(files, fn(one) {
            case one == renamed {
              True -> moved
              False -> one
            }
          })
        False -> files
      }
    }
    Error(Nil) -> files
  }
}
