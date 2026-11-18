import albedo_ext_links/ledger
import albedo_ext_links/presence
import albedo_sdk/client_api
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/input
import albedo_sdk/location
import albedo_sdk/storage
import albedo_web/etag
import gleam/dict
import gleam/dynamic/decode
import gleam/http.{Delete, Get, Post}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/uri
import mist

fn failure(error: ledger.Failure) -> api.Failure {
  case error {
    ledger.PageChanged ->
      api.invalid("links page changed; read the collection again")
    ledger.Changed -> api.Failure(412, "precondition_failed", "links changed")
    ledger.AlreadyLinked -> api.Failure(409, "already_linked", "already linked")
    ledger.MemberNotLinked -> api.Failure(404, "not_found", "member not linked")
    ledger.MigrationConflict(alias, origin) ->
      api.Failure(
        409,
        "link_migration_conflict",
        "Legacy membership for "
          <> alias
          <> " conflicts with the group for "
          <> origin,
      )
    ledger.Storage(detail) -> api.Failure(503, "storage_failed", detail)
  }
}

fn workspace(text: String) -> Result(String, api.Failure) {
  use _ <- result.try(case string.byte_size(text) <= 4096 {
    True -> Ok(Nil)
    False -> Error(api.invalid("workspace exceeds its byte limit"))
  })
  location.parse(text)
  |> result.map(location.to_string)
  |> result.map_error(api.invalid)
}

pub fn dispatch(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use query <- result.try(
    api.parameters(req, case req.method {
      Get -> ["workspace", "view", "limit", "next"]
      Post -> ["workspace", "view"]
      Delete -> ["workspace", "view", "member"]
      _ -> []
    }),
  )
  use own <- result.try(
    list.key_find(query, "workspace")
    |> result.replace_error(api.invalid("workspace is required"))
    |> result.try(workspace),
  )
  use group <- result.try(
    ledger.read(daemon.storage, daemon.origins, own)
    |> result.map_error(failure),
  )
  case req.method, path {
    Get, ["groups"] -> {
      use limit <- result.try(api.integer_parameter(query, "limit", 50, 200))
      use _ <- result.try(case limit > 0 {
        True -> Ok(Nil)
        False -> Error(api.invalid("limit must be positive"))
      })
      let binding =
        "links:" <> group.workspace <> ":" <> int.to_string(group.revision)
      use offset <- result.try(case list.key_find(query, "next") {
        Error(_) -> Ok(0)
        Ok(token) ->
          api.page_state(daemon.home, binding, token)
          |> result.replace_error(api.invalid("invalid page token"))
          |> result.try(fn(text) {
            int.parse(text)
            |> result.replace_error(api.invalid("invalid page token"))
          })
      })
      use group <- result.try(
        ledger.page(daemon.storage, daemon.origins, own, group, offset, limit)
        |> result.map_error(failure),
      )
      let members =
        api.bounded_items(group.members, 100_000, 0, json.string)
        |> list.map(fn(item) { item.0 })
      let next = case group.total > offset + list.length(members) {
        True ->
          json.string(api.page_token(
            daemon.home,
            binding,
            int.to_string(offset + list.length(members)),
          ))
        False -> json.null()
      }
      case list.key_find(query, "view") {
        Ok("configuration") ->
          Ok(
            api.reply(200, configuration(group, members, next))
            |> response.set_header("etag", ledger.etag(group)),
          )
        Error(_) -> {
          let observations = presence.presences(daemon.hosts, members, 5000)
          let sessions = daemon.sessions()
          let rows =
            list.map2(members, observations, fn(member, observation) {
              let host =
                location.parse(member)
                |> result.replace_error(Nil)
                |> result.try(location.ssh_target)
                |> option.from_result
              json.object([
                #("workspace", json.string(member)),
                #(
                  "session_count",
                  json.int(
                    list.count(sessions, fn(info) { info.cwd == member }),
                  ),
                ),
                #(
                  "host",
                  json.nullable(host, fn(target) {
                    api.host(daemon.hosts.observe(target, False))
                  }),
                ),
                #("exists", case observation {
                  presence.Here -> json.bool(True)
                  presence.Gone -> json.bool(False)
                  presence.Unknown(..) -> json.null()
                }),
              ])
            })
          use client_page <- result.try(
            descriptor(group, members)
            |> result.map_error(api.Failure(
              500,
              "invalid_client_declaration",
              _,
            )),
          )
          Ok(api.reply(
            200,
            json.object([
              #("configuration_resource", resource(group, members, next)),
              #("page", client_page),
              #("presence", json.array(rows, fn(row) { row })),
              #("next", next),
            ]),
          ))
        }
        _ -> Error(api.invalid("unsupported links view"))
      }
    }
    Post, ["groups"] -> {
      use _ <- result.try(configuration_view(query))
      use _ <- result.try(api.require_match(req, ledger.etag(group)))
      use fields <- result.try(
        api.body(req, ["other_workspace", "other_etag"], {
          use other <- decode.field("other_workspace", decode.string)
          use etag <- decode.field("other_etag", decode.string)
          decode.success(#(other, etag))
        }),
      )
      use other <- result.try(workspace(fields.0))
      use _ <- result.try(
        daemon.hosts.workspace(other)
        |> result.map_error(fn(failure) { api.invalid(failure.detail) }),
      )
      use changed <- result.try(
        ledger.merge(
          daemon.storage,
          daemon.origins,
          own,
          ledger.etag(group),
          other,
          fields.1,
        )
        |> result.map_error(failure),
      )
      let notifications =
        joined(changed.0.members, changed.1.members)
        |> list.append(joined(changed.1.members, changed.0.members))
      Ok(api.reply(200, change(daemon, changed.2, notifications)))
    }
    Delete, ["groups"] -> {
      use _ <- result.try(configuration_view(query))
      use _ <- result.try(api.require_match(req, ledger.etag(group)))
      use member <- result.try(
        list.key_find(query, "member")
        |> result.replace_error(api.invalid("member is required"))
        |> result.try(workspace),
      )
      use changed <- result.try(
        ledger.unlink(
          daemon.storage,
          daemon.origins,
          own,
          ledger.etag(group),
          member,
        )
        |> result.map_error(failure),
      )
      let member = changed.2
      let rest = list.filter(changed.0.members, fn(value) { value != member })
      let notes = [
        Note(
          member,
          "The user unlinked this workspace from "
            <> string.join(rest, ", ")
            <> ": memory and the work ledger cover only this workspace again. Nothing was deleted.",
          [],
        ),
        ..list.map(rest, fn(value) {
          Note(
            value,
            "The user unlinked "
              <> member
              <> " from this workspace's group: its memory and work items are no longer read here. Nothing was deleted.",
            [],
          )
        })
      ]
      Ok(api.reply(200, change(daemon, changed.1, notes)))
    }
    _, ["groups"] ->
      Error(api.Failure(405, "method_not_allowed", "unsupported links method"))
    _, _ -> Error(api.Failure(404, "not_found", "links resource not found"))
  }
}

fn configuration_view(
  query: List(#(String, String)),
) -> Result(Nil, api.Failure) {
  case list.key_find(query, "view") {
    Ok("configuration") -> Ok(Nil)
    _ -> Error(api.invalid("membership writes require view=configuration"))
  }
}

fn url(workspace: String) -> String {
  "/extensions/links/groups?workspace="
  <> uri.percent_encode(workspace)
  <> "&view=configuration"
}

fn configuration(
  group: ledger.Group,
  members: List(String),
  next: json.Json,
) -> json.Json {
  json.object([
    #("workspace", json.string(group.workspace)),
    #("group_id", json.string(ledger.group_id(group))),
    #("members", json.array(members, json.string)),
    #("revision", json.string(int.to_string(group.revision))),
    #("next", next),
  ])
}

fn resource(
  group: ledger.Group,
  members: List(String),
  next: json.Json,
) -> json.Json {
  api.resource(
    url(group.workspace),
    ledger.etag(group),
    configuration(group, members, next),
  )
}

/// What the sessions in `workspace` are told about a change to its group.
/// `joined` names the workspaces that joined it, which the host asks each
/// recipient's active extensions to describe (`Daemon.linked_summaries`).
type Note {
  Note(workspace: String, text: String, joined: List(String))
}

fn joined(members: List(String), others: List(String)) -> List(Note) {
  let text =
    "The user linked this workspace with "
    <> string.join(others, ", ")
    <> ": memory and the work ledger now also read their notes and items. What you write stays in this workspace."
  list.map(members, fn(member) { Note(member, text, others) })
}

/// The note `session` reads: the change, then what its active extensions
/// say about the workspaces that joined (`summaries`, by session).
fn told(
  summaries: dict.Dict(String, List(String)),
  session: String,
  note: Note,
) -> String {
  dict.get(summaries, session)
  |> result.unwrap([])
  |> list.fold(note.text, fn(text, summary) { text <> " " <> summary })
}

fn notification_targets(
  daemon: extension.Daemon,
  notes: List(Note),
) -> List(#(String, Note)) {
  let sessions = daemon.sessions()
  let notes =
    dict.from_list(list.map(notes, fn(note) { #(note.workspace, note) }))
  let origins = daemon.origins
  let by_workspace = {
    use db <- storage.snapshot(daemon.storage)
    sessions
    |> list.map(fn(info) { info.cwd })
    |> list.unique
    |> list.filter_map(fn(workspace) {
      dict.get(notes, origins.origin(db, workspace))
      |> result.map(fn(note) { #(workspace, note) })
    })
    |> dict.from_list
  }
  list.filter_map(sessions, fn(info) {
    dict.get(by_workspace, info.cwd)
    |> result.map(fn(note) { #(info.id, note) })
  })
}

fn change(
  daemon: extension.Daemon,
  group: ledger.Group,
  notes: List(Note),
) -> json.Json {
  let members =
    list.take(group.members, 200)
    |> api.bounded_items(100_000, 0, json.string)
    |> list.map(fn(item) { item.0 })
  daemon.invalidate(list.map(notes, fn(note) { url(note.workspace) }), [], True)
  let targets = notification_targets(daemon, notes)
  // One host call answers every recipient within its deadline, so a slow
  // summary for one session holds back no other session's note.
  let summaries =
    targets
    |> list.filter_map(fn(target) {
      case { target.1 }.joined {
        [] -> Error(Nil)
        joined -> Ok(extension.LinkedRecipient(target.0, joined))
      }
    })
    |> fn(recipients) {
      case recipients {
        [] -> dict.new()
        _ -> daemon.linked_summaries(recipients)
      }
    }
  let #(outcomes, _) =
    list.fold(targets, #([], 0), fn(state, target) {
      let outcome =
        daemon.inbox.post(
          daemon.storage,
          input.note(
            target.0,
            "links",
            "workspace links changed",
            "<system-note>"
              <> told(summaries, target.0, target.1)
              <> "</system-note>",
          ),
        )
      let outcome =
        json.object([
          #("session_id", json.string(target.0)),
          #(
            "notification",
            api.notification(case outcome {
              Ok(_) -> api.Queued
              Error(_) ->
                api.Failed("the session could not accept the links note")
            }),
          ),
        ])
      case state.1 < 200 {
        True -> #([outcome, ..state.0], state.1 + 1)
        False -> state
      }
    })
  json.object([
    #(
      "resource",
      resource(group, members, case group.total > list.length(members) {
        True ->
          json.string(api.page_token(
            daemon.home,
            "links:" <> group.workspace <> ":" <> int.to_string(group.revision),
            int.to_string(list.length(members)),
          ))
        False -> json.null()
      }),
    ),
    #(
      "notifications",
      json.array(list.reverse(outcomes), fn(outcome) { outcome }),
    ),
    #("notification_count", json.int(list.length(targets))),
    #("truncated", json.bool(list.length(targets) > 200)),
  ])
}

fn descriptor(
  group: ledger.Group,
  members: List(String),
) -> Result(json.Json, String) {
  page(group, members) |> result.map(client_api.page)
}

pub fn page(
  group: ledger.Group,
  members: List(String),
) -> Result(client_api.Page, String) {
  let etag = ledger.etag(group)
  let query = [
    #("workspace", client_api.Literal(json.string(group.workspace))),
    #("view", client_api.Literal(json.string("configuration"))),
  ]
  use declared_actions <- result.try(
    client_api.actions([
      client_api.Action(
        id: "merge",
        label: "link",
        keyboard_hint: "ctrl+o",
        confirmation: None,
        fields: [
          client_api.Field(
            ..client_api.text_field("other_workspace", True),
            label: "workspace",
            description: "path or host:/path",
          ),
        ],
        operation: client_api.Operation(
          ..client_api.operation_defaults(
            "mergeLinkGroups",
            Post,
            "/extensions/links/groups",
            200,
          ),
          query: query,
          headers: [
            #("If-Match", client_api.Literal(json.string(etag))),
          ],
          body: client_api.form_body(["other_workspace"]),
        ),
      ),
      client_api.Action(
        id: "unlink",
        label: "unlink",
        keyboard_hint: "ctrl+x",
        confirmation: Some(
          "Unlink this workspace? Its memory and work items will remain.",
        ),
        fields: [],
        operation: client_api.Operation(
          ..client_api.operation_defaults(
            "unlinkWorkspace",
            Delete,
            "/extensions/links/groups",
            200,
          ),
          query: [
            #("member", client_api.Row("/resource/value/member")),
            ..query
          ],
          headers: [#("If-Match", client_api.Row("/resource/etag"))],
        ),
      ),
    ]),
  )
  Ok(client_api.Page(
    title: "links",
    summary: int.to_string(group.total - 1) <> " linked",
    empty_state: "not linked",
    glance: None,
    actions: declared_actions,
    rows: list.map(members, fn(member) {
      client_api.PageRow(
        id: etag.strong(member) |> string.replace("\"", ""),
        text: member,
        badge: None,
        tone: "plain",
        detail: None,
        resource: api.resource(
          url(group.workspace),
          etag,
          json.object([#("member", json.string(member))]),
        ),
      )
    }),
  ))
}
