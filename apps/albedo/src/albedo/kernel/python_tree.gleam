//// The Python tree a local kernel starts from, and the saved copies of the
//// trees that booted.
////
//// New kernels start from the daemon's own tree, which in a checkout is the
//// working tree: a half-saved edit there reaches every fresh boot. Each tree
//// a fresh local kernel starts cleanly from is copied under the home by its
//// bundle digest, and `good` names the newest. A fresh boot that fails can
//// try that copy instead (`kernel.gleam`), so a broken tree never leaves a
//// session without a kernel.
////
//// A kernel booting from a saved copy claims it first, and the claim lasts
//// until the daemon has confirmed the kernel and its jobs gone, which
//// releases it (`supervision.remove_run_dir`). Jobs run the copy's shims and
//// can outlive the kernel, so the kernel's own exit does not release it.
//// Pruning spares every claimed copy, and claims and pruning take the same
//// lock, so a boot never starts from a copy that pruning is removing.

import albedo_bytes/digest
import albedo_bytes/scalars
import albedo_clock
import albedo_env
import albedo_env/log
import albedo_file
import albedo_file/info as file_info
import albedo_ports/subprocess
import albedo_sdk/priv
import albedo_sdk/settings
import gleam/bit_array
import gleam/crypto
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order.{type Order}
import gleam/result
import gleam/string

/// Saved trees kept besides the newest and the claimed ones.
const good_kept = 4

/// The directory under the saved trees holding one claim per kernel, named
/// by its run directory's name and naming the saved tree it runs from.
const claims_dir = "claims"

/// Why no local kernel can start. Erlang callers read it as
/// `{unavailable, Reason}`.
pub type Missing {
  Unavailable(String)
}

/// The kernel's interpreter and absolute script path. Packaged launches pin
/// the interpreter, and source checkouts can sync the project's environment.
pub fn local_paths() -> Result(#(String, String), Missing) {
  case priv.shipped("python/albedo_kernel.py") {
    None -> Error(Unavailable("albedo's priv directory is missing"))
    Some(script) ->
      local_paths_in(script, albedo_env.lookup("ALBEDO_KERNEL_PYTHON"))
  }
}

/// Resolve a local launch against the given kernel script and override.
pub fn local_paths_in(
  script: String,
  override: Option(String),
) -> Result(#(String, String), Missing) {
  let script = absname(script)
  let root = dirname(script)
  let development = join(root, ".venv/bin/python")
  let path = case override {
    Some(path) ->
      case string.starts_with(path, "/") {
        True ->
          subprocess.on_path(path)
          |> result.replace_error(Unavailable(
            "kernel interpreter is not executable: " <> path,
          ))
        False ->
          Error(Unavailable("ALBEDO_KERNEL_PYTHON must be an absolute path"))
      }
    None ->
      case albedo_file.is_regular(development) {
        True -> checkout_python(root, development)
        False ->
          subprocess.on_path("python3")
          |> result.replace_error(Unavailable("python3 not found on PATH"))
      }
  }
  result.map(path, fn(python) { #(python, script) })
}

// uv and stdlib venv record the interpreter version under different keys.
// Only reject a known stale environment, without starting Python to probe it.
fn checkout_python(root: String, python: String) -> Result(String, Missing) {
  let versions = {
    use requirement <- result.try(
      setting(join(root, "pyproject.toml"), ["requires-python"]),
    )
    use floor <- result.try(case string.split(requirement, "\"") {
      ["", ">=" <> floor, ""] -> Ok(floor)
      _ -> Error(Nil)
    })
    use #(minimum_major, minimum_minor) <- result.try(major_minor(floor))
    use version <- result.try(
      setting(join(root, ".venv/pyvenv.cfg"), ["version_info", "version"]),
    )
    use #(major, minor) <- result.map(major_minor(version))
    let stale =
      major < minimum_major
      || { major == minimum_major && minor < minimum_minor }
    #(stale, version, floor)
  }
  case versions {
    Ok(#(True, version, floor)) ->
      Error(Unavailable(
        python
        <> " uses Python "
        <> version
        <> "; the kernel requires Python "
        <> floor
        <> " or newer. Run `uv sync --locked --project python` from the checkout root.",
      ))
    _ -> Ok(python)
  }
}

fn setting(file: String, keys: List(String)) -> Result(String, Nil) {
  use bytes <- result.try(albedo_file.read(file))
  use text <- result.try(bit_array.to_string(bytes))
  string.split(text, "\n")
  |> list.find_map(fn(line) {
    case string.split_once(line, "=") {
      Ok(#(key, value)) ->
        case list.contains(keys, string.trim(key)) {
          True -> Ok(string.trim(value))
          False -> Error(Nil)
        }
      Error(Nil) -> Error(Nil)
    }
  })
}

fn major_minor(version: String) -> Result(#(Int, Int), Nil) {
  case string.split(version, ".") {
    [major, minor, ..] -> {
      use major <- result.try(int.parse(major))
      use minor <- result.map(int.parse(minor))
      #(major, minor)
    }
    _ -> Error(Nil)
  }
}

/// Python and the bridge beside the packaged kernel script.
pub fn paths() -> Result(#(String, String), Missing) {
  use #(python, script) <- result.map(local_paths())
  #(python, join(dirname(script), "albedo_bridge.py"))
}

/// Python and the bridge of the newest saved tree, when there is one and it
/// is not the daemon's tree as it reads now.
pub fn fallback_paths() -> Result(#(String, String), Nil) {
  use #(python, script) <- result.try(
    local_paths() |> result.replace_error(Nil),
  )
  use named <- result.try(albedo_file.read(join(good_root(), "good")))
  use named <- result.try(bit_array.to_string(named))
  let saved = string.trim(named)
  let bridge = join(join(good_root(), saved), "albedo_bridge.py")
  case
    albedo_file.is_regular(bridge) && digest(dirname(script)) != Some(saved)
  {
    True -> Ok(#(python, bridge))
    False -> Error(Nil)
  }
}

/// Claim the saved tree `bridge` is in for the local kernel whose run
/// directory is `run_dir`, before that kernel starts. Pruning spares the tree
/// until `release` is called for the same run directory. An error when the
/// tree is gone or the claim cannot be written.
pub fn claim(bridge: String, run_dir: String) -> Result(Nil, String) {
  claim_in(good_root(), bridge, run_dir)
}

/// `claim` against the saved trees under `root`.
pub fn claim_in(
  root: String,
  bridge: String,
  run_dir: String,
) -> Result(Nil, String) {
  let tree = dirname(bridge)
  let claimed =
    albedo_file.with_lock(root, albedo_file.Forever, fn() {
      case albedo_file.is_regular(bridge) {
        False -> Error("the saved python tree " <> tree <> " is gone")
        True -> {
          let marker = claim_path(root, run_dir)
          use _ <- result.try(
            written(ensure_dir(marker), "make " <> dirname(marker))
            |> result.map_error(describe),
          )
          written(
            file_write(marker, bit_array.from_string(basename(tree))),
            "write " <> marker,
          )
          |> result.map_error(describe)
        }
      }
    })
  case claimed {
    Ok(answer) -> answer
    Error(Nil) -> Error("the saved python trees' lock was not granted")
  }
}

/// Release the claim of the local kernel whose run directory is `run_dir`,
/// if it made one. Only the daemon's confirmation that the kernel and its
/// jobs are gone may call this.
pub fn release(run_dir: String) -> Nil {
  release_in(good_root(), run_dir)
}

/// `release` against the saved trees under `root`.
pub fn release_in(root: String, run_dir: String) -> Nil {
  albedo_file.delete(claim_path(root, run_dir))
}

fn claim_path(root: String, run_dir: String) -> String {
  join_all(root, [claims_dir, basename(run_dir)])
}

/// The saved trees that kernels claim.
fn claimed(root: String) -> List(String) {
  let claims = join(root, claims_dir)
  case file_info.list(claims) {
    Ok(names) ->
      list.filter_map(names, fn(name) {
        use bytes <- result.try(albedo_file.read(join(claims, name)))
        use text <- result.map(bit_array.to_string(bytes))
        string.trim(text)
      })
    Error(_) -> []
  }
}

fn describe(saved: Saved) -> String {
  case saved {
    Changed -> "the tree changed"
    Failed(reason) -> reason
  }
}

/// Whether a bridge path is in the daemon's own tree, not a saved copy.
pub fn primary(bridge: String) -> Bool {
  case local_paths() {
    Ok(#(_, script)) -> dirname(script) == dirname(bridge)
    Error(_) -> True
  }
}

/// A fresh local kernel from the daemon's own tree reached ready on the
/// bundle its port owner hashed. That tree boots, so it is saved, off the
/// boot path.
pub fn keep(bridge: String, bundle: String) -> Nil {
  case primary(bridge) {
    True -> {
      process.spawn_unlinked(fn() {
        case save_in(good_root(), dirname(bridge), bundle) {
          Ok(Nil) -> Nil
          Error(reason) ->
            log.warning("albedo_python: kernel tree save failed: " <> reason)
        }
      })
      Nil
    }
    False -> Nil
  }
}

/// `albedo_bundle.digest()` of the tree at `root`: SHA-256 over each Python source or root lock
/// file's relative path and bytes, ordered by path components as pathlib
/// sorts, in lowercase hex. `None` when the tree cannot be read.
pub fn digest(root: String) -> Option(String) {
  let hashed = {
    use files <- result.try(python_files(root, []))
    list.sort(files, compare_parts)
    |> list.try_fold(crypto.new_hasher(crypto.Sha256), fn(hasher, parts) {
      let relative = string.join(parts, "/")
      use bytes <- result.map(albedo_file.read(join(root, relative)))
      hasher
      |> crypto.hash_chunk(<<relative:utf8>>)
      |> crypto.hash_chunk(bytes)
    })
  }
  case hashed {
    Ok(hasher) -> Some(digest.hex(crypto.digest(hasher)))
    Error(Nil) -> None
  }
}

fn python_files(
  root: String,
  directory: List(String),
) -> Result(List(List(String)), Nil) {
  use names <- result.try(
    file_info.list(join_all(root, directory)) |> result.replace_error(Nil),
  )
  list.filter(names, fn(name) { name != ".venv" })
  |> list.try_map(fn(name) {
    let parts = list.append(directory, [name])
    case is_dir(join_all(root, parts)) {
      True -> python_files(root, parts)
      False ->
        case
          string.ends_with(name, ".py")
          || parts == ["pyproject.toml"]
          || parts == ["uv.lock"]
        {
          True -> Ok([parts])
          False -> Ok([])
        }
    }
  })
  |> result.map(list.flatten)
}

/// Erlang's order of lists of binaries: component by component, bytewise,
/// a prefix first.
fn compare_parts(left: List(String), right: List(String)) -> Order {
  case left, right {
    [], [] -> order.Eq
    [], _ -> order.Lt
    _, [] -> order.Gt
    [a, ..left], [b, ..right] ->
      case string.compare(a, b) {
        order.Eq -> compare_parts(left, right)
        other -> other
      }
  }
}

fn good_root() -> String {
  absname(join(settings.home(), "kernel-bundles"))
}

type Saved {
  Changed
  Failed(String)
}

/// Save the tree at `directory`, whose bundle digest is `bundle`, under
/// `root`, name it the newest, and prune: the saved trees besides it and the
/// claimed ones are cut to the newest four. A tree edited while it was
/// copied is not saved, and is no error.
pub fn save_in(
  root: String,
  directory: String,
  bundle: String,
) -> Result(Nil, String) {
  let saved = {
    use _ <- result.try(store(root, directory, bundle))
    let next = join(root, ".good-" <> unique())
    use _ <- result.try(written(
      file_write(next, bit_array.from_string(bundle)),
      "write " <> next,
    ))
    use _ <- result.try(written(
      rename(next, join(root, "good")),
      "rename " <> next,
    ))
    prune(root, bundle)
  }
  case saved {
    Ok(Nil) | Error(Changed) -> Ok(Nil)
    Error(Failed(reason)) -> Error(reason)
  }
}

/// The copy of `directory` under `root/bundle`, or the touched existing one.
fn store(
  root: String,
  directory: String,
  bundle: String,
) -> Result(Nil, Saved) {
  let target = join(root, bundle)
  case is_dir(target) {
    True -> {
      let now = albedo_clock.local_parts(albedo_clock.system_ms())
      let _ = change_time(target, #(now.date, now.time))
      Ok(Nil)
    }
    False -> {
      let copy = join(root, ".copy-" <> unique())
      use _ <- result.try(written(ensure_dir(join(copy, "x")), "make " <> copy))
      use _ <- result.try(copy_tree(directory, copy))
      // An edit while copying makes another tree than the one that booted.
      case digest(copy) == Some(bundle) {
        True -> {
          case rename(copy, target) == ok() {
            True -> Nil
            // Another boot saved it first.
            False -> {
              let _ = del_dir_r(copy)
              Nil
            }
          }
          Ok(Nil)
        }
        False -> {
          let _ = del_dir_r(copy)
          Error(Changed)
        }
      }
    }
  }
}

fn copy_tree(from: String, to: String) -> Result(Nil, Saved) {
  use names <- result.try(
    file_info.list(from)
    |> result.map_error(fn(reason) {
      Failed(
        "list " <> from <> ": " <> atom.to_string(file_info.reason(reason)),
      )
    }),
  )
  list.try_each(names, fn(name) {
    let source = join(from, name)
    let destination = join(to, name)
    case name {
      "__pycache__" | ".ruff_cache" | ".venv" -> Ok(Nil)
      _ ->
        case is_dir(source) {
          True -> {
            use _ <- result.try(written(
              make_dir(destination),
              "make " <> destination,
            ))
            copy_tree(source, destination)
          }
          False ->
            case copy(source, destination) {
              Ok(_) -> Ok(Nil)
              Error(reason) ->
                Error(Failed(
                  "copy " <> source <> ": " <> string.inspect(reason),
                ))
            }
        }
    }
  })
}

/// Saved trees beyond the newest few go, except claimed ones: a live kernel
/// may still import from its tree, and its jobs run its shims.
fn prune(root: String, keep: String) -> Result(Nil, Saved) {
  let pruned =
    albedo_file.with_lock(root, albedo_file.Forever, fn() {
      prune_unclaimed(root, keep)
    })
  case pruned {
    Ok(answer) -> answer
    Error(Nil) -> Error(Failed("the saved python trees' lock was not granted"))
  }
}

fn prune_unclaimed(root: String, keep: String) -> Result(Nil, Saved) {
  use names <- result.try(
    file_info.list(root)
    |> result.map_error(fn(reason) {
      Failed(
        "list " <> root <> ": " <> atom.to_string(file_info.reason(reason)),
      )
    }),
  )
  let claimed = claimed(root)
  names
  |> list.filter(fn(name) {
    scalars.length(name) == 64
    && name != keep
    && !list.contains(claimed, name)
    && is_dir(join(root, name))
  })
  |> list.map(fn(name) { #(modified(join(root, name)), name) })
  |> list.sort(fn(a, b) {
    case int.compare(b.0, a.0) {
      order.Eq -> string.compare(b.1, a.1)
      other -> other
    }
  })
  |> list.drop(good_kept)
  |> list.each(fn(old) { del_dir_r(join(root, old.1)) })
  Ok(Nil)
}

fn modified(path: String) -> Int {
  case file_info.read(path) {
    Ok(info) -> info.mtime
    Error(_) -> 0
  }
}

fn written(answer: Dynamic, action: String) -> Result(Nil, Saved) {
  case answer == ok() {
    True -> Ok(Nil)
    False -> Error(Failed(action <> ": " <> string.inspect(answer)))
  }
}

fn unique() -> String {
  int.to_string(unique_integer([Positive]))
}

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

fn join_all(root: String, parts: List(String)) -> String {
  list.fold(parts, root, join)
}

type UniqueOption {
  Positive
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer(options: List(UniqueOption)) -> Int

@external(erlang, "filename", "join")
fn join(directory: String, name: String) -> String

@external(erlang, "filename", "dirname")
fn dirname(path: String) -> String

@external(erlang, "filename", "basename")
fn basename(path: String) -> String

@external(erlang, "filename", "absname")
fn absname(path: String) -> String

@external(erlang, "filelib", "is_dir")
fn is_dir(path: String) -> Bool

@external(erlang, "filelib", "ensure_dir")
fn ensure_dir(path: String) -> Dynamic

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "copy")
fn copy(source: String, destination: String) -> Result(Int, Dynamic)

@external(erlang, "file", "rename")
fn rename(from: String, to: String) -> Dynamic

@external(erlang, "file", "write_file")
fn file_write(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

@external(erlang, "file", "change_time")
fn change_time(
  path: String,
  time: #(#(Int, Int, Int), #(Int, Int, Int)),
) -> Dynamic
