//// Load a workspace's .envrc into its sessions' `run()` jobs once the person
//// says so, the way direnv loads it into their shell. The choice is per
//// workspace (folder.gleam); the kernel's `direnv` plugin brings the job
//// environment up to date before each `run()`. robot-docs/direnv.md.

import albedo/harness/client_api
import albedo/harness/command
import albedo/harness/extension
import albedo/harness/extensions/direnv/folder.{Load}
import albedo/harness/extensions/direnv/service
import albedo/harness/host
import gleam/http
import gleam/json
import gleam/option.{Some}

pub fn extension() -> extension.Extension {
  extension.Extension(
    "direnv",
    "Load a workspace's .envrc into run() jobs, once the person allows it.",
    ["python", "run"],
    [
      extension.CommandPlugin([
        command.resource(
          "/direnv",
          "Show whether this folder's .envrc loads into run() jobs, or change it.",
          [],
        ),
      ]),
      extension.ClientPlugin([
        client_api.Command(
          "/direnv",
          client_api.Read,
          [],
          client_api.Operation(
            ..client_api.operation_defaults(
              "getDirenvFolder",
              http.Get,
              "/extensions/direnv/folders",
              200,
            ),
            query: [#("workspace", client_api.Session("/workspace"))],
          ),
        ),
      ]),
      extension.ServicePlugin(extension.Service(
        fn(_, _) { extension.Admission(extension.DaemonToken, 4096) },
        service.handle,
      )),
      extension.ManagedPlugin(fn(_, _, workspace) {
        Ok(
          extension.Managed(
            ..extension.empty(),
            python_modules: ["direnv"],
            routes: [
              #("direnv", fn(context: host.Context, method, _) {
                case method {
                  "direnv.state" -> Ok(state(context, workspace))
                  _ -> Error(#("invalid", "unknown direnv operation"))
                }
              }),
            ],
          ),
        )
      }),
    ],
    folder.initialise,
  )
}

/// What the kernel needs before a job starts: the folder, whether to load its
/// .envrc, and the direnv to run. Read per `run()`, so a choice made while the
/// kernel runs applies to its next job.
fn state(context: host.Context, workspace: String) -> json.Json {
  let directory = folder.directory(workspace)
  json.object([
    #("directory", json.nullable(directory, json.string)),
    #(
      "load",
      json.bool(
        directory != option.None
        && folder.choice(context.store, workspace) == Some(Load),
      ),
    ),
    #("direnv", json.nullable(folder.executable(), json.string)),
  ])
}
