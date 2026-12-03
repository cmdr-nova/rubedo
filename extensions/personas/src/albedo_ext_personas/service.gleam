import albedo_ext_personas/catalog
import albedo_ext_personas/ledger
import albedo_ext_personas/parser
import albedo_ext_personas/reload
import albedo_sdk/compaction_prompt
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/personas
import albedo_sdk/storage as store
import albedo_web/etag
import gleam/dynamic/decode
import gleam/http.{Delete, Get, Post, Put}
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string
import mist

fn failure(e: personas.Error) -> api.Failure {
  case e {
    personas.Invalid(s) -> api.invalid(s)
    personas.NotFound -> api.Failure(404, "not_found", "persona not found")
    personas.Storage(s) -> api.Failure(503, "storage_failed", s)
  }
}

fn validator(d: personas.Definition) -> String {
  etag.strong(json.to_string(personas.encode(d)))
}

fn detail(d: personas.Definition) -> response.Response(mist.ResponseData) {
  api.reply(200, personas.encode(d))
  |> response.set_header("etag", validator(d))
}

fn scope(query: List(#(String, String))) -> Result(String, api.Failure) {
  use workspace <- result.try(
    list.key_find(query, "workspace")
    |> result.replace_error(api.invalid("workspace is required")),
  )
  case string.byte_size(workspace) <= 4096 {
    True -> Ok(workspace)
    False -> Error(api.invalid("workspace exceeds limit"))
  }
}

pub fn dispatch(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use query <- result.try(
    api.parameters(req, case req.method, path {
      Post, ["import"]
      | Post, ["reload"]
      | Put, ["items", _]
      | Post, ["items", _, "preview"]
      -> []
      _, _ -> ["workspace"]
    }),
  )
  case req.method, path {
    Post, ["reload"] -> {
      use workspace <- result.try(
        api.body(req, ["workspace"], {
          use workspace <- decode.field("workspace", decode.string)
          decode.success(workspace)
        }),
      )
      use outcome <- result.try(
        reload.run(daemon.storage, daemon.home, workspace)
        |> result.map_error(failure),
      )
      let conflicts =
        json.array(outcome.conflicts, fn(item) {
          json.object([
            #("id", json.string(item.id)),
            #("workspace", json.string(item.workspace)),
            #("message", json.string(item.message)),
          ])
        })
      let errors =
        json.array(outcome.errors, fn(item) {
          json.object([
            #("path", json.string(item.path)),
            #("message", json.string(item.message)),
          ])
        })
      Ok(api.reply(
        200,
        json.object([
          #("imported", json.array(outcome.imported, personas.encode_metadata)),
          #("unchanged", json.array(outcome.unchanged, json.string)),
          #("conflicts", conflicts),
          #("errors", errors),
        ]),
      ))
    }
    Get, ["items"] -> {
      use workspace <- result.try(scope(query))
      use items <- result.try(
        store.snapshot(daemon.storage, fn(db) {
          ledger.list_metadata(db, workspace)
        })
        |> result.map_error(failure),
      )
      let body =
        json.object([#("items", json.array(items, personas.encode_metadata))])
      use _ <- result.try(catalog.budget(body) |> result.map_error(api.invalid))
      Ok(api.reply(200, body))
    }
    Get, ["items", id] -> {
      use workspace <- result.try(scope(query))
      use d <- result.try(
        store.snapshot(daemon.storage, fn(db) { ledger.get(db, workspace, id) })
        |> result.map_error(failure),
      )
      Ok(detail(d))
    }
    Get, ["items", id, "export"] -> {
      use workspace <- result.try(scope(query))
      use d <- result.try(
        store.snapshot(daemon.storage, fn(db) { ledger.get(db, workspace, id) })
        |> result.map_error(failure),
      )
      Ok(api.reply(
        200,
        json.object([
          #("filename", json.string(d.id <> ".md")),
          #("content", json.string(parser.export(d))),
        ]),
      ))
    }
    Post, ["import"] -> {
      use input <- result.try(
        api.body(req, ["workspace", "path"], {
          use workspace <- decode.field("workspace", decode.string)
          use path <- decode.field("path", decode.string)
          decode.success(#(workspace, path))
        }),
      )
      use d <- result.try(
        parser.load(daemon.home, input.0, input.1)
        |> result.map_error(api.invalid),
      )
      use _ <- result.try(catalog.validate(d) |> result.map_error(api.invalid))
      store.query(daemon.storage, fn(db) {
        use _ <- result.try(import_precondition(
          req,
          ledger.head(db, d.workspace, d.id),
        ))
        use d <- result.try(
          ledger.import_file(db, d)
          |> result.map_error(fn(message) { failure(personas.Storage(message)) }),
        )
        Ok(detail(d))
      })
    }
    Post, ["items", id, "preview"] -> {
      use #(workspace, input) <- result.try(author_input(req))
      let previous =
        store.snapshot(daemon.storage, fn(db) { ledger.head(db, workspace, id) })
      use _ <- result.try(preview_precondition(req, previous))
      use definition <- result.try(resolve_author(
        daemon.home,
        workspace,
        id,
        input,
        previous,
      ))
      // An observed validator also guards a source-base change during file reads.
      use _ <- result.try(preview_precondition(
        req,
        store.snapshot(daemon.storage, fn(db) { ledger.head(db, workspace, id) }),
      ))
      Ok(api.reply(
        200,
        json.object([#("instructions", json.string(definition.instructions))]),
      ))
    }
    Put, ["items", id] -> {
      use #(workspace, input) <- result.try(author_input(req))
      let previous =
        store.snapshot(daemon.storage, fn(db) { ledger.head(db, workspace, id) })
      use _ <- result.try(import_precondition(req, previous))
      use definition <- result.try(resolve_author(
        daemon.home,
        workspace,
        id,
        input,
        previous,
      ))
      store.query(daemon.storage, fn(db) {
        let current = ledger.head(db, workspace, id)
        use _ <- result.try(import_precondition(req, current))
        case current == previous {
          False ->
            Error(api.Failure(
              412,
              "precondition_failed",
              "persona changed while resolving includes",
            ))
          True -> {
            use saved <- result.try(
              ledger.save(db, definition) |> result.map_error(failure),
            )
            Ok(detail(saved))
          }
        }
      })
    }
    Delete, ["items", id] -> {
      use workspace <- result.try(scope(query))
      store.query(daemon.storage, fn(db) {
        use d <- result.try(
          ledger.get_exact(db, workspace, id) |> result.map_error(failure),
        )
        use _ <- result.try(api.require_match(req, validator(d)))
        use _ <- result.try(
          ledger.archive(db, workspace, id) |> result.map_error(failure),
        )
        Ok(api.reply(204, json.null()))
      })
    }
    _, _ -> Error(api.Failure(404, "not_found", "persona resource not found"))
  }
}

fn author_input(
  req: request.Request(BitArray),
) -> Result(#(String, parser.Edit), api.Failure) {
  api.body(
    req,
    [
      "workspace",
      "name",
      "description",
      "model",
      "effort",
      "body",
      "includes",
      "compaction",
    ],
    {
      use workspace <- decode.field("workspace", decode.string)
      use name <- decode.field("name", decode.string)
      use description <- decode.field("description", decode.string)
      use model <- decode.field("model", decode.optional(decode.string))
      use effort <- decode.field("effort", decode.optional(decode.string))
      use body <- decode.field("body", decode.string)
      use includes <- decode.field("includes", decode.list(decode.string))
      use compaction <- decode.optional_field(
        "compaction",
        None,
        decode.optional(compaction_prompt.decoder()),
      )
      decode.success(#(
        workspace,
        parser.Edit(
          name,
          description,
          model,
          effort,
          body,
          includes,
          compaction,
        ),
      ))
    },
  )
}

fn resolve_author(
  home: String,
  workspace: String,
  id: String,
  input: parser.Edit,
  current: Result(personas.Definition, personas.Error),
) -> Result(personas.Definition, api.Failure) {
  use source <- result.try(case current {
    Ok(current) -> Ok(current.source)
    Error(personas.NotFound) -> Ok(parser.source(home, workspace, id))
    Error(error) -> Error(failure(error))
  })
  use definition <- result.try(
    parser.edit(home, workspace, source, id, input)
    |> result.map_error(api.invalid),
  )
  use _ <- result.try(
    catalog.validate(definition) |> result.map_error(api.invalid),
  )
  Ok(definition)
}

fn preview_precondition(
  req: request.Request(a),
  current: Result(personas.Definition, personas.Error),
) -> Result(Nil, api.Failure) {
  case request.get_header(req, "if-match") {
    Ok(_) -> import_precondition(req, current)
    Error(_) -> Ok(Nil)
  }
}

fn import_precondition(
  req: request.Request(a),
  current: Result(personas.Definition, personas.Error),
) -> Result(Nil, api.Failure) {
  case
    request.get_header(req, "if-match"),
    request.get_header(req, "if-none-match")
  {
    Ok(_), Ok(_) ->
      Error(api.invalid("supply exactly one persona precondition"))
    Error(_), Error(_) ->
      Error(api.Failure(
        428,
        "precondition_required",
        "If-Match or If-None-Match is required",
      ))
    Ok(_), Error(_) -> {
      use d <- result.try(
        current
        |> result.map_error(fn(e) {
          case e {
            personas.NotFound ->
              api.Failure(412, "precondition_failed", "persona does not exist")
            _ -> failure(e)
          }
        }),
      )
      api.require_match(req, validator(d))
    }
    Error(_), Ok(_) -> {
      use _ <- result.try(api.require_creation(req))
      case current {
        Error(personas.NotFound) -> Ok(Nil)
        Ok(d) if d.archived -> Ok(Nil)
        Ok(_) ->
          Error(api.Failure(
            412,
            "precondition_failed",
            "persona already exists",
          ))
        Error(e) -> Error(failure(e))
      }
    }
  }
}
