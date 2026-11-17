//// Albedo's host resources (`sdk/host_resources`): its priv directory,
//// resolved once, the two policies it starts Python scripts under, and the
//// CA roots its trust policy keeps (`harness/trust`). Each
//// entry point installs them before anything reads them (robot-docs/
//// runtime.md, "Host resources"):
////
//// - `albedo.main`, first, for the daemon and the storage commands. That is
////   before a standby reads its module manifests and before
////   `boot_code.prepare` points the code path at its snapshot, which would
////   move what the application's priv directory answers.
//// - The root test runner, `test/albedo_test.gleam`, before any test.
////
//// A sealing VM (`build_identity.seal_build`) installs nothing: building the
//// extension declarations reads no host resource.
////
//// The record captures only the resolved directory, and each launch reads
//// the environment when it runs, so a standby that installs before its
//// handover launches with the daemon's environment after it.

import albedo/harness/kernel/environment
import albedo/harness/kernel/python_tree
import albedo/harness/process_name
import albedo/harness/sdk/host_resources.{type PythonScript, Resources}
import albedo/harness/trust
import albedo_bytes/text
import albedo_ports
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/port.{type Port}
import gleam/list
import gleam/option.{type Option, None, Some}

/// Installs albedo's host resources for the rest of the VM's life.
pub fn install() -> Nil {
  let assets = priv_directory()
  host_resources.install(Resources(
    assets:,
    open_python: fn(request) { open_python(assets, request) },
    open_kernel_script:,
    trusted_roots: trust.cacerts,
  ))
}

/// Albedo's priv directory, with a link resolved to its target: a
/// checkout's build tree links it to the source priv, and a rebuild by
/// another toolchain deletes that link under a running daemon until it
/// relinks it.
fn priv_directory() -> Option(String) {
  case text.from_characters(code_priv_dir(atom.create("albedo"))) {
    Ok(Some(priv)) ->
      case read_link(priv) {
        Ok(target) ->
          case text.from_characters(absname(target, filename_dirname(priv))) {
            Ok(Some(resolved)) -> Some(resolved)
            _ -> Some(priv)
          }
        Error(_) -> Some(priv)
      }
    _ -> None
  }
}

/// Starts `assets/python/<script>` under `python3` from `PATH`, in the
/// script's directory, with the request's variables added to the daemon's
/// trusted environment.
fn open_python(
  assets: Option(String),
  request: PythonScript,
) -> Result(Port, String) {
  case albedo_ports.find_executable("python3"), assets {
    Error(Nil), _ -> Error("python3 not found on PATH")
    _, None -> Error("albedo priv directory not found")
    Ok(python), Some(priv) -> {
      let path =
        filename_absname(filename_join(priv, "python/" <> request.script))
      let environment =
        list.append(
          list.map(trust.environment(), fn(entry) {
            #(entry.0, to_dynamic(entry.1))
          }),
          additions(request),
        )
      albedo_ports.start(process_name.python(python, request.label), [
        albedo_ports.Binary,
        albedo_ports.ExitStatus,
        albedo_ports.UseStdio,
        albedo_ports.Hide,
        albedo_ports.Args(["-u", path]),
        albedo_ports.Cd(filename_dirname(path)),
        albedo_ports.Env(environment),
        ..request.settings
      ])
    }
  }
}

/// Starts `<script>` beside the kernel's own script under the daemon's
/// interpreter, with the request's variables added to the cleaned
/// environment.
fn open_kernel_script(request: PythonScript) -> Result(Port, String) {
  case python_tree.local_paths() {
    Error(python_tree.Unavailable(reason)) -> Error(reason)
    Ok(#(python, kernel)) ->
      albedo_ports.start(process_name.python(python, request.label), [
        albedo_ports.Binary,
        albedo_ports.ExitStatus,
        albedo_ports.UseStdio,
        albedo_ports.Hide,
        albedo_ports.Args([
          "-u",
          filename_join(filename_dirname(kernel), request.script),
        ]),
        albedo_ports.Env(list.append(environment.clean(), additions(request))),
        ..request.settings
      ])
  }
}

fn additions(request: PythonScript) -> List(#(Charlist, Dynamic)) {
  list.map(request.environment, fn(entry) {
    #(charlist.from_string(entry.0), to_dynamic(binary_to_list(entry.1)))
  })
}

@external(erlang, "code", "priv_dir")
fn code_priv_dir(application: Atom) -> Dynamic

@external(erlang, "file", "read_link")
fn read_link(path: String) -> Result(Dynamic, Dynamic)

@external(erlang, "filename", "absname")
fn absname(path: Dynamic, directory: String) -> Dynamic

@external(erlang, "filename", "join")
fn filename_join(directory: String, name: String) -> String

@external(erlang, "filename", "dirname")
fn filename_dirname(path: String) -> String

@external(erlang, "filename", "absname")
fn filename_absname(path: String) -> String

@external(erlang, "erlang", "binary_to_list")
fn binary_to_list(text: String) -> Charlist

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(value: a) -> Dynamic
