//// Instruction and prompt file discovery over generated workspaces and homes.
//// The defects: a file read from the wrong location or under the wrong name
//// (case, extension, the SYSTEM files taken for instructions), locations or
//// directory entries out of order, a SYSTEM replacement read past its
//// highest-priority match, an unreadable lower match failing the prompt, an
//// oversized prompt file loaded or silently dropped, a disabled or oversized
//// instruction file loaded, a disabled file read at all, and the
//// 128-file limit counted after capability filtering. Real files in a scratch
//// directory are the only way to reach discovery; a daemon adds nothing.

import albedo/workspace/instruction_files
import albedo_file
import albedo_property
import albedo_protect
import albedo_sdk/capabilities
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/order

import gleam/string
import qcheck.{type Generator}

/// Project root, project .agents, project .albedo, home .agents, home .albedo.
const locations = 5

const names = [
  "AGENTS.md", "agents.MD", "CLAUDE.md", "cLaUdE.Md", "a.md", "a.MD", "z.md",
  "SYSTEM.md", "system.MD", "APPEND_SYSTEM.md", "ApPeNd_SyStEm.Md", "notes.txt",
  "README",
]

const one_mib = 1_048_576

type Content {
  Text
  NotUtf8
  Oversized
  /// A directory carrying a file's name.
  Directory
}

type Entry {
  Entry(location: Int, name: String, content: Content, enabled: Bool)
}

type Layout {
  Layout(entries: List(Entry), project: Bool)
}

fn content() -> Generator(Content) {
  qcheck.from_weighted_generators(#(12, qcheck.return(Text)), [
    #(3, qcheck.return(NotUtf8)),
    #(1, qcheck.return(Oversized)),
    #(1, qcheck.return(Directory)),
  ])
}

fn entry() -> Generator(Entry) {
  use location <- qcheck.bind(qcheck.bounded_int(0, locations - 1))
  use name <- qcheck.bind(qcheck.from_generators(
    qcheck.return("AGENTS.md"),
    list.map(names, qcheck.return),
  ))
  use content <- qcheck.bind(content())
  use enabled <- qcheck.map(
    qcheck.from_weighted_generators(#(3, qcheck.return(True)), [
      #(1, qcheck.return(False)),
    ]),
  )
  Entry(location, name, content, enabled)
}

fn layout() -> Generator(Layout) {
  use entries <- qcheck.bind(qcheck.generic_list(
    entry(),
    qcheck.bounded_int(0, 14),
  ))
  use project <- qcheck.map(
    qcheck.from_weighted_generators(#(5, qcheck.return(True)), [
      #(1, qcheck.return(False)),
    ]),
  )
  // One file per name and location: a later duplicate would overwrite it,
  // and so would a name differing only in case where the filesystem folds it.
  let fold = case folds_case() {
    True -> string.lowercase
    False -> fn(name) { name }
  }
  let key = fn(entry: Entry) { #(entry.location, fold(entry.name)) }
  let entries =
    list.unique(list.map(entries, key))
    |> list.filter_map(fn(wanted) {
      list.find(entries, fn(entry) { key(entry) == wanted })
    })
  Layout(entries, project)
}

pub fn instructions_follow_location_then_name_order_test_() -> albedo_property.Timed {
  use <- albedo_property.within(300)
  use layout <- albedo_property.run(60, layout())
  use workspace, home <- with_tree(layout)
  let project = case layout.project {
    True -> Ok(workspace)
    False -> Error("on another host")
  }
  let preferences = instruction_preferences(layout)
  let answer =
    instruction_files.load_with(project, home, fn() { Ok(preferences) })
  let candidates =
    instruction_candidates(layout)
    |> list.filter(fn(entry) { entry.enabled })
  let failed = list.find(candidates, fn(entry) { entry.content == NotUtf8 })
  case failed, answer {
    Ok(entry), Error(message) -> {
      assert string.contains(message, display(entry))
    }
    Ok(entry), Ok(_) ->
      panic as { "loaded an invalid enabled file " <> display(entry) }
    Error(Nil), Error(message) -> panic as { "refused: " <> message }
    Error(Nil), Ok(#(text, warnings)) -> {
      let loaded = list.filter(candidates, fn(entry) { entry.content == Text })
      check_warnings(layout, candidates, warnings)
      check_file_order(layout, loaded, text)
      check_heading_scope(loaded, text)
    }
  }
}

fn instruction_preferences(layout: Layout) -> capabilities.Preferences {
  let overrides =
    layout.entries
    |> list.filter(fn(entry) { !entry.enabled })
    |> list.map(fn(entry) { #(#("instructions", key(entry)), False) })
    |> dict.from_list
  capabilities.scoped(empty_config(), overrides)
}

fn check_warnings(
  layout: Layout,
  candidates: List(Entry),
  warnings: List(String),
) -> Nil {
  let expected_warnings =
    list.filter(candidates, fn(entry) { entry.content == Oversized })
    |> list.map(fn(entry) {
      display(entry) <> " exceeds 1 MiB and was not loaded"
    })
  let skipped = case layout.project {
    True -> []
    False -> ["project instruction files skipped: on another host"]
  }
  assert warnings == list.append(skipped, expected_warnings)
}

fn check_file_order(layout: Layout, loaded: List(Entry), text: String) -> Nil {
  // Each loaded file appears once, under its own heading, in order.
  let positions =
    list.map(loaded, fn(entry) {
      assert count(text, marker(entry)) == 1
      let assert Ok(#(before, _)) = string.split_once(text, marker(entry))
      assert string.ends_with(before, "### " <> display(entry) <> "\n\n")
      string.length(before)
    })
  assert positions == list.sort(positions, int.compare)
  // No other file's text is loaded.
  list.each(layout.entries, fn(entry) {
    case list.contains(loaded, entry) {
      True -> Nil
      False -> {
        assert count(text, marker(entry)) == 0
      }
    }
  })
}

fn check_heading_scope(loaded: List(Entry), text: String) -> Nil {
  // Project files come before the global heading, global ones after it,
  // and albedo's own instructions after every user file.
  let assert Ok(#(project_part, global_part)) =
    string.split_once(text, "## Global user preferences")
  list.each(loaded, fn(entry) {
    case entry.location < 3 {
      True -> {
        assert string.contains(project_part, marker(entry))
      }
      False -> {
        assert string.contains(global_part, marker(entry))
      }
    }
  })
  assert string.contains(project_part, "## Project-level conventions")
    == list.any(loaded, fn(entry) { entry.location < 3 })
  let assert Ok(#(_, builtin)) =
    string.split_once(global_part, "### albedo/python-cells.md")
  list.each(loaded, fn(entry) {
    assert !string.contains(builtin, marker(entry))
  })
}

pub fn system_takes_the_first_match_and_append_takes_every_match_test_() -> albedo_property.Timed {
  use <- albedo_property.within(300)
  use layout <- albedo_property.run(60, layout())
  use workspace, home <- with_tree(layout)
  let project = case layout.project {
    True -> Ok(workspace)
    False -> Error("on another host")
  }
  check_first_prompt(layout, project, home)
  check_appended_prompts(layout, project, home)
}

fn check_first_prompt(
  layout: Layout,
  project: Result(String, String),
  home: String,
) -> Nil {
  let system = prompt_candidates(layout, "system.md")
  let replacement =
    instruction_files.named(project, home, "SYSTEM.md", instruction_files.First)
  case system {
    [] -> {
      assert replacement == Ok(None)
    }
    [first, ..] ->
      case first.content {
        NotUtf8 | Oversized -> {
          let assert Error(message) = replacement
          assert string.contains(message, display(first))
        }
        _ -> {
          assert replacement == Ok(Some(prompt_text(first)))
        }
      }
  }
}

fn check_appended_prompts(
  layout: Layout,
  project: Result(String, String),
  home: String,
) -> Nil {
  let appended = prompt_candidates(layout, "append_system.md")
  let all =
    instruction_files.named(
      project,
      home,
      "APPEND_SYSTEM.md",
      instruction_files.All,
    )
  let unreadable = fn(entry: Entry) {
    entry.content == NotUtf8 || entry.content == Oversized
  }
  case list.find(appended, unreadable), appended {
    Ok(entry), _ -> {
      let assert Error(message) = all
      assert string.contains(message, display(entry))
    }
    Error(Nil), [] -> {
      assert all == Ok(None)
    }
    Error(Nil), _ -> {
      assert all
        == Ok(Some(string.join(list.map(appended, prompt_text), "\n\n")))
    }
  }
}

/// An oversized prompt file fails the read rather than being skipped, because
/// `named` has no warning channel: a dropped SYSTEM.md or APPEND_SYSTEM.md
/// would silently change the system prompt.
pub fn oversized_prompt_files_fail_instead_of_being_skipped_test() -> Nil {
  let layout =
    Layout(
      [
        Entry(0, "SYSTEM.md", Oversized, True),
        Entry(3, "SYSTEM.md", Text, True),
        Entry(1, "APPEND_SYSTEM.md", Text, True),
        Entry(4, "APPEND_SYSTEM.md", Oversized, True),
      ],
      True,
    )
  use workspace, home <- with_tree(layout)
  let assert Error(system) =
    instruction_files.named(
      Ok(workspace),
      home,
      "SYSTEM.md",
      instruction_files.First,
    )
  assert string.contains(system, "SYSTEM.md")
  let assert Error(appended) =
    instruction_files.named(
      Ok(workspace),
      home,
      "APPEND_SYSTEM.md",
      instruction_files.All,
    )
  assert string.contains(appended, "~/.albedo/APPEND_SYSTEM.md")
}

/// The limit counts every discovered file, including the ones capability
/// preferences turn off, and albedo's own instructions do not count.
pub fn more_than_128_discovered_instruction_files_fail_test() -> Nil {
  list.each([128, 129], fn(total) {
    let entries =
      int.range(from: total, to: 0, with: [], run: list.prepend)
      |> list.map(fn(n) { Entry(1, "i-" <> pad(n) <> ".md", Text, False) })
    let layout = Layout(entries, True)
    use workspace, home <- with_tree(layout)
    let overrides =
      list.map(entries, fn(entry) { #(#("instructions", key(entry)), False) })
      |> dict.from_list
    let answer =
      instruction_files.load_with(Ok(workspace), home, fn() {
        Ok(capabilities.scoped(empty_config(), overrides))
      })
    case total {
      128 -> {
        let assert Ok(#(text, [])) = answer
        assert count(text, "<m1-") == 0
      }
      _ -> {
        let assert Error(_) = answer
        Nil
      }
    }
  })
}

/// No file at all is read when nothing is discovered, so a broken preference
/// store cannot fail a workspace without instruction files.
pub fn preferences_are_read_only_when_a_file_is_discovered_test() -> Nil {
  use workspace, home <- with_tree(Layout([], True))
  // albedo's own instructions are always discovered.
  assert instruction_files.load_with(Ok(workspace), home, fn() {
      Error("broken preferences")
    })
    == Error("broken preferences")
}

/// A workspace that is also the home directory, as an agent with its own
/// machine has: every file in .agents and .albedo is discovered twice, once
/// as a project file and once as a global one, and the model would be given
/// the same instructions twice.
pub fn a_workspace_that_is_the_home_directory_reads_each_file_once_test() -> Nil {
  let entries = [
    Entry(1, "a.md", Text, True),
    Entry(2, "z.md", Text, True),
  ]
  use _workspace, home <- with_tree(Layout(entries, True))
  list.each(entries, fn(entry) {
    let path = case entry.location {
      1 -> home <> "/.agents"
      _ -> home <> "/.albedo"
    }
    write(path <> "/" <> entry.name, <<marker(entry):utf8>>)
  })
  let assert Ok(#(text, _)) =
    instruction_files.load_with(Ok(home), home, fn() {
      Ok(capabilities.scoped(empty_config(), dict.new()))
    })
  list.each(entries, fn(entry) {
    assert count(text, marker(entry)) == 1
  })
  // Kept as the home-directory file it is, not as a project one.
  assert string.contains(text, "~/.agents/a.md")
  assert string.contains(text, "~/.albedo/z.md")
  assert !string.contains(text, "### .agents/a.md")
}

// --- The documented rules ---

/// The files the contract loads as instructions, in load order: the root
/// takes AGENTS.md and CLAUDE.md in any case, the other locations any `.md`
/// other than the two SYSTEM files; locations in priority order, entries
/// sorted by name; no project files when the project is on another host.
fn instruction_candidates(layout: Layout) -> List(Entry) {
  ordered(layout, fn(entry) {
    let lower = string.lowercase(entry.name)
    case entry.location {
      0 -> lower == "agents.md" || lower == "claude.md"
      _ ->
        string.ends_with(lower, ".md")
        && lower != "system.md"
        && lower != "append_system.md"
    }
  })
}

/// The files named `lower`, in any case and any location, in priority order.
fn prompt_candidates(layout: Layout, lower: String) -> List(Entry) {
  ordered(layout, fn(entry) { string.lowercase(entry.name) == lower })
}

fn ordered(layout: Layout, keep: fn(Entry) -> Bool) -> List(Entry) {
  layout.entries
  |> list.filter(fn(entry) {
    keep(entry)
    && entry.content != Directory
    && { layout.project || entry.location >= 3 }
  })
  |> list.sort(fn(a, b) {
    case int.compare(a.location, b.location) {
      order.Eq -> string.compare(a.name, b.name)
      other -> other
    }
  })
}

fn display(entry: Entry) -> String {
  case entry.location {
    0 -> entry.name
    1 -> ".agents/" <> entry.name
    2 -> ".albedo/" <> entry.name
    3 -> "~/.agents/" <> entry.name
    _ -> "~/.albedo/" <> entry.name
  }
}

/// The capability preference key of an instruction file.
fn key(entry: Entry) -> String {
  case entry.location < 3 {
    True -> "project:" <> display(entry)
    False -> "global:" <> display(entry)
  }
}

fn marker(entry: Entry) -> String {
  "<m" <> int.to_string(entry.location) <> "-" <> entry.name <> ">"
}

/// What a readable prompt file holds.
fn prompt_text(entry: Entry) -> String {
  marker(entry)
}

fn count(text: String, part: String) -> Int {
  list.length(string.split(text, part)) - 1
}

fn pad(n: Int) -> String {
  string.pad_start(int.to_string(n), 3, "0")
}

// --- Scratch trees ---

fn with_tree(layout: Layout, run: fn(String, String) -> Nil) -> Nil {
  let root =
    "/tmp/albedo-instruction-files-" <> int.to_string(int.random(1_000_000_000))
  let workspace = root <> "/workspace"
  let home = root <> "/home"
  albedo_file.ensure_parent(workspace <> "/.keep")
  albedo_file.ensure_parent(home <> "/.keep")
  list.each(layout.entries, fn(entry) {
    let path = case entry.location {
      0 -> workspace
      1 -> workspace <> "/.agents"
      2 -> workspace <> "/.albedo"
      3 -> home <> "/.agents"
      _ -> home <> "/.albedo"
    }
    let path = path <> "/" <> entry.name
    case entry.content {
      Directory -> albedo_file.ensure_parent(path <> "/inner.md")
      NotUtf8 -> write(path, <<"<m":utf8, 255, 254>>)
      Text -> write(path, <<marker(entry):utf8>>)
      Oversized ->
        write(path, <<marker(entry):utf8, string.repeat("x", one_mib):utf8>>)
    }
  })
  albedo_protect.finally(fn() { run(workspace, home) }, fn() {
    delete_tree(root)
  })
}

/// Whether the scratch filesystem takes names differing only in case for one
/// file, as macOS does by default.
fn folds_case() -> Bool {
  let probe =
    "/tmp/albedo-instruction-case-" <> int.to_string(int.random(1_000_000_000))
  write(probe <> "x", <<>>)
  let folded = is_file(probe <> "X")
  let _ = albedo_file.delete(probe <> "x")
  folded
}

@external(erlang, "filelib", "is_file")
fn is_file(path: String) -> Bool

fn write(path: String, bytes: BitArray) -> Nil {
  albedo_file.ensure_parent(path)
  let assert Ok(Nil) = albedo_file.write_private(path, bytes)
  Nil
}

fn empty_config() -> Dynamic {
  dynamic.properties([])
}

@external(erlang, "file", "del_dir_r")
fn delete_tree(path: String) -> Dynamic
