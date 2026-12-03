import albedo_bytes/digest
import albedo_model as types
import albedo_model/size
import albedo_property
import albedo_sdk/capability
import albedo_sdk/command
import albedo_sdk/compaction
import albedo_sdk/core_tables
import albedo_sdk/extension
import albedo_sdk/hosts
import albedo_sdk/images
import albedo_sdk/input
import albedo_sdk/kernel
import albedo_sdk/key_environment
import albedo_sdk/links
import albedo_sdk/location
import albedo_sdk/peers
import albedo_sdk/selection
import albedo_sdk/session_control
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transfer
import albedo_sdk/worktree
import albedo_sqlite
import gleam/bit_array
import gleam/bytes_tree
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import mist
import qcheck
import sqlight

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b

fn test_store() -> store.Store {
  let tables =
    core_tables.Tables(
      sessions: core_tables.Sessions(
        names: fn(_, _) { Error("unused") },
        summaries: fn(_, _) { Error("unused") },
        find: fn(_, _) { Error("unused") },
        all: fn(_) { Error("unused") },
        occupied: fn(_, _) { Error("unused") },
        standing: fn(_, _) { Error("unused") },
        importing: fn(_, _) { Error("unused") },
        info: fn(_, _) { Error("unused") },
        listing: fn(_, _, _, _) { Error("unused") },
        acp_marker: fn(_, _) { Error("unused") },
        context_use: fn(_, _) { Error("unused") },
        prompts_metadata: fn(_, _) { Error("unused") },
        prompt_snapshot: fn(_, _) { Error("unused") },
        assistant_name: fn(_, _) { Error("unused") },
      ),
      family: core_tables.Family(
        member: fn(_, _) { Error("unused") },
        children: fn(_, _) { Error("unused") },
        named: fn(_, _, _) { Error("unused") },
        address: fn(_, _) { Error("unused") },
        remote: fn(_, _, _) { Error("unused") },
        started_by: fn(_, _) { Error("unused") },
        role: fn(_, _) { Error("unused") },
        set_role: fn(_, _, _) { Error("unused") },
        verifier: fn(_, _) { Error("unused") },
        set_verifier: fn(_, _, _) { Error("unused") },
        peer_closed: fn(_, _) { Error("unused") },
      ),
      transcript: core_tables.Transcript(
        snapshot: fn(_, _) { Error("unused") },
        source_stats: fn(_, _, _) { Error("unused") },
        latest_user_seq: fn(_, _, _, _) { Error("unused") },
        rows_before: fn(_, _, _) { Error("unused") },
        seqs: fn(_, _, _, _) { Error("unused") },
        span: fn(_, _, _) { Error("unused") },
        image_fits: fn(_, _, _, _) { Error("unused") },
        sources: fn(_, _, _, _, _) { Error("unused") },
        conversation_page: fn(_, _, _, _) { Error("unused") },
        user_payload: fn(_, _, _) { Error("unused") },
        uploads: fn(_, _, _, _) { Error("unused") },
        newest: fn(_, _, _) { Error("unused") },
        bounds: fn(_, _) { Error("unused") },
        window: fn(_, _) { Error("unused") },
        candidates: fn(_, _, _) { Error("unused") },
      ),
      mail: core_tables.Mail(
        statuses: fn(_, _) { Error("unused") },
        queued: fn(_, _) { Error("unused") },
        filed: fn(_, _, _, _, _) { Error("unused") },
        unfiled_recipients: fn(_, _) { Error("unused") },
        file: fn(_, _, _) { Error("unused") },
        requested: fn(_, _) { Error("unused") },
      ),
      images: core_tables.Images(
        payload: fn(db, hash) {
          albedo_sqlite.rows(
            "SELECT data FROM images WHERE hash = ?1",
            on: db,
            with: [sqlight.text(hash)],
            expecting: decode.at([0], decode.bit_array)
              |> decode.map(core_tables.Bytes),
          )
          |> result.map(list.first)
          |> result.map(option.from_result)
        },
        insert: fn(db, blobs) {
          list.try_each(blobs, fn(blob) {
            let #(hash, b64) = blob
            let assert Ok(raw) = bit_array.base64_decode(b64)
            albedo_sqlite.run(
              "INSERT OR IGNORE INTO images(hash, data) VALUES(?1, ?2)",
              on: db,
              with: [sqlight.text(hash), sqlight.blob(raw)],
            )
          })
        },
      ),
      requests: core_tables.Requests(
        last_turn: fn(_, _) { Error("unused") },
        outputs: fn(_, _, _) { Error("unused") },
      ),
      transfers: core_tables.Transfers(occurrence: fn(_, _, _, _) {
        Error("unused")
      }),
    )
  let assert Ok(ledger) =
    store.start(
      ":memory:",
      fn(db) {
        albedo_sqlite.exec(
          "CREATE TABLE IF NOT EXISTS images(hash TEXT PRIMARY KEY, data BLOB);",
          on: db,
        )
      },
      tables,
    )
  ledger
}

fn dummy_inbox() -> input.Inbox {
  input.Inbox(
    initialise: fn(_) { Ok(Nil) },
    post: fn(_, _) { Ok(False) },
    post_in: fn(_, _) { Ok(False) },
    post_image_event_in: fn(_, _) { Ok(False) },
    defer_events_in: fn(_, _, _, _) { Ok(Nil) },
    withdraw: fn(_, _, _) { Ok(False) },
    waiting: fn(_, _, _) { Ok([]) },
  )
}

fn dummy_selection() -> selection.Selection {
  selection.Selection(
    enabled_by_default: fn(_) { False },
    session_allows: fn(_, _, _) { False },
    raised_caps: fn() { [] },
    raise_cap: fn(_, _) { Ok(Nil) },
  )
}

pub fn images_insert_validates_digests_base64_and_host_handle_test() -> Nil {
  let ledger = test_store()
  let host = storage.host(ledger)
  let declared = storage.declare(storage.new(ledger, "ext", []), [])
  albedo_property.run(
    60,
    qcheck.string_from(qcheck.printable_ascii_codepoint()),
    fn(suffix) {
      let raw = bit_array.from_string("img:" <> suffix)
      let b64 = bit_array.base64_encode(raw, True)
      let hash = digest.hex(digest.sha256(<<b64:utf8>>))

      // Valid blob inserts on Host handle and reads back through reader/bytes.
      let assert Ok(Nil) =
        storage.query(host, fn(db) { images.insert(host, db, [#(hash, b64)]) })
      let assert Ok(stored_b64) = images.reader(host)(hash)
      assert stored_b64 == b64
      let assert Ok(image) =
        types.image("image/png", b64, 1, 1, bit_array.byte_size(raw))
      let assert Ok(decoded) = images.bytes(host, image)
      assert decoded == raw

      // Extension handle cannot call host-only images.insert.
      let assert Error(_) =
        storage.query(declared, fn(db) {
          images.insert(declared, db, [#(hash, b64)])
        })

      // Invalid hash length, uppercase hex, non-hex char, and hash mismatch fail.
      let assert Error(_) =
        storage.query(host, fn(db) {
          images.insert(host, db, [#(string.drop_end(hash, 1), b64)])
        })
      let assert Error(_) =
        storage.query(host, fn(db) {
          images.insert(host, db, [#(string.uppercase(hash), b64)])
        })
      let assert Error(_) =
        storage.query(host, fn(db) {
          images.insert(host, db, [#("z" <> string.drop_start(hash, 1), b64)])
        })
      let other_b64 = bit_array.base64_encode(<<"other":utf8>>, True)
      let other_hash = digest.hex(digest.sha256(<<other_b64:utf8>>))
      let assert Error(_) =
        storage.query(host, fn(db) {
          images.insert(host, db, [#(other_hash, b64)])
        })

      // Empty, invalid base64, and non-canonical (whitespace or unpadded) payloads fail.
      let assert Error(_) =
        storage.query(host, fn(db) {
          images.insert(host, db, [
            #(digest.hex(digest.sha256(<<>>)), ""),
          ])
        })
      let bad_b64 = "not!base64!"
      let assert Error(_) =
        storage.query(host, fn(db) {
          images.insert(host, db, [
            #(digest.hex(digest.sha256(<<bad_b64:utf8>>)), bad_b64),
          ])
        })
      let padded_b64 = bit_array.base64_encode(<<"x":utf8>>, False)
      let assert Error(_) =
        storage.query(host, fn(db) {
          images.insert(host, db, [
            #(digest.hex(digest.sha256(<<padded_b64:utf8>>)), padded_b64),
          ])
        })
      let spaced_b64 = b64 <> "\n"
      let assert Error(_) =
        storage.query(host, fn(db) {
          images.insert(host, db, [
            #(digest.hex(digest.sha256(<<spaced_b64:utf8>>)), spaced_b64),
          ])
        })
      Nil
    },
  )
  store.close(ledger)
}

pub fn images_reader_and_bytes_gate_unbound_extension_handles_test() -> Nil {
  let ledger = test_store()
  let host = storage.host(ledger)
  let raw = <<"hello-image":utf8>>
  let b64 = bit_array.base64_encode(raw, True)
  let hash = digest.hex(digest.sha256(<<b64:utf8>>))
  let assert Ok(Nil) =
    storage.query(host, fn(db) { images.insert(host, db, [#(hash, b64)]) })
  let assert Ok(img) = types.image("image/png", b64, 1, 1, 11)

  let unbound_denied = storage.declare(storage.new(ledger, "ext", []), [])
  let bound = storage.bind(unbound_denied, "session-1")
  let unbound_history =
    storage.declare(storage.new(ledger, "ext", []), [capability.History])

  assert images.reader(unbound_denied)(hash) == Error(Nil)
  assert images.bytes(unbound_denied, img) == Error(Nil)
  assert images.reader(bound)(hash) == Ok(b64)
  assert images.bytes(bound, img) == Ok(raw)
  assert images.reader(unbound_history)(hash) == Ok(b64)
  assert images.bytes(unbound_history, img) == Ok(raw)
  store.close(ledger)
}

pub fn links_create_in_requires_host_or_declared_table_test() -> Nil {
  let ledger = test_store()
  let host = storage.host(ledger)
  let without_table = storage.declare(storage.new(ledger, "other", []), [])
  let with_table =
    storage.declare(storage.new(ledger, "links", ["workspace_links"]), [])

  let assert Error(_) =
    storage.query(without_table, fn(db) { links.create_in(without_table, db) })
  let assert Ok(Nil) =
    storage.query(with_table, fn(db) { links.create_in(with_table, db) })
  let assert Ok(Nil) = storage.query(host, fn(db) { links.create_in(host, db) })
  store.close(ledger)
}

pub fn host_only_extension_extractors_refuse_declared_handles_test() -> Nil {
  let ledger = test_store()
  let host = storage.host(ledger)
  let declared = storage.declare(storage.new(ledger, "ext", []), [])
  let bound = storage.bind(declared, "s1")
  let reached = process.new_subject()
  let ping = fn() { process.send(reached, True) }

  let startup =
    extension.Startup(
      dummy_inbox(),
      fn(_, _, _) { Nil },
      dummy_selection(),
      peers.empty(),
      declared,
    )
  let assert Error(_) = extension.install([], [], [], startup)

  let transfer_adapter =
    transfer.Adapter(
      ..transfer.declare("ext", [], []),
      bindings: fn(_) {
        ping()
        Ok([])
      },
      disarm: fn(_, _) {
        ping()
        Ok(Nil)
      },
      occurrences: fn(_, _, _) {
        ping()
        Ok([])
      },
      refuse: fn(_, _) {
        ping()
        Ok(None)
      },
      activate: fn(_, _) {
        ping()
        Ok(Nil)
      },
    )
  let strategy =
    compaction.Strategy(
      "ext",
      fn(_, _) {
        ping()
        Ok(compaction.View([], None, False, 0))
      },
      fn(_, _) {
        ping()
        Ok(False)
      },
      True,
    )
  let notes_layer =
    compaction.Notes(
      "ext",
      fn(_, _, prepared) {
        ping()
        Ok(prepared)
      },
      fn(_, _, prepared) {
        ping()
        Ok(prepared)
      },
    )
  let service =
    extension.Service(
      fn(_, _) { extension.Admission(extension.DaemonToken, 0) },
      fn(_, _, _, _) {
        ping()
        response.new(204) |> response.set_body(mist.Bytes(bytes_tree.new()))
      },
    )
  let provider =
    extension.ModelProvider(
      "ext",
      fn(_) {
        ping()
        None
      },
      Some(fn(_) {
        ping()
        extension.FastUnavailable("unused")
      }),
    )

  let ext =
    extension.Extension(
      "ext",
      "ext",
      [],
      [
        extension.TransferPlugin(transfer_adapter),
        extension.CompactionPlugin(strategy),
        extension.NotesPlugin(notes_layer),
        extension.ServicePlugin(service),
        extension.ModelProviderPlugin(provider),
        extension.CyberCatalogPlugin(fn(_) {
          ping()
          Ok([])
        }),
        extension.CyberAccessPlugin(fn(_) {
          ping()
          Ok(True)
        }),
      ],
      extension.no_initialise,
      tables: [],
      uses: [],
    )
  let installed = [ext]

  let assert [adapter] = extension.transfers(installed)
  let assert Error(_) =
    adapter.bindings(transfer.BindingsContext([], fn(_) { None }, declared))
  let assert Error(_) =
    adapter.disarm(
      declared,
      transfer.Binding(
        transfer.Webhook,
        "id",
        "s",
        "lbl",
        "det",
        None,
        None,
        None,
      ),
    )
  let assert Error(_) = adapter.occurrences(declared, ["s"], 0)
  let assert Error(_) =
    adapter.refuse(declared, transfer.Arrival(transfer.Webhook, "id", "s"))

  let assert Some(comp) = extension.compaction(installed)
  let comp_ctx =
    compaction.Context(
      session: "s",
      model: "m",
      source: "src",
      capacity: None,
      session_window: None,
      force: False,
      summarize: fn(_) { Error(compaction.Unfinished("unused")) },
      prior: fn(a) { Ok(compaction.Prior([], a, None)) },
      images: types.any_images,
      compacting: fn(_) { Nil },
      project: fn(rows) {
        Ok(list.map(rows, fn(r) { r })) |> result.map(fn(_) { [] })
      },
      replayable: fn() { False },
      current: None,
      storage: declared,
      sizing: compaction.estimated_sizing(
        size.Route("", "", size.by_bytes),
        "",
        [],
      ),
    )
  let assert Error(_) = comp.project(comp_ctx, [])
  let assert Error(_) = comp.compact(comp_ctx, [])

  let assert [note] = extension.notes(installed)
  let prepared = compaction.Prepared([], None, False, 0)
  let assert Error(_) = note.project(comp_ctx, [], prepared)
  let assert Error(_) = note.compact(comp_ctx, [], prepared)

  let assert Ok(svc) = extension.service(installed, "ext")
  let daemon =
    extension.Daemon(
      "/tmp",
      dummy_inbox(),
      fn(_, _, _) { Error("unused") },
      fn(_, _) { [] },
      fn() { fn(_, _) { [] } },
      fn() { [] },
      fn() { Ok([]) },
      fn(_, _, _) { Nil },
      fn(_, _) { Nil },
      fn(_, _) { "" },
      fn(s) { command.Context(fn(_) { Ok(coerce(Nil)) }, s) },
      fn(_) { Ok(session_control.RunningState(False)) },
      fn() { Error(Nil) },
      kernel.Jobs(list: fn(_, _) { Ok([]) }, read: fn(_, _, _, _, _) {
        Error(kernel.Unavailable("unused"))
      }),
      hosts.Hosts(
        observe: fn(t, _) {
          hosts.Observation(t, "unknown", None, None, None, None)
        },
        exists: fn(_, _) { Error(hosts.Warming) },
        workspace: fn(_) { Error(location.Invalid("/missing")) },
      ),
      worktree.no_origins(),
      fn(_) { dict.new() },
      declared,
    )
  let req =
    request.new() |> request.set_method(http.Get) |> request.set_body(<<>>)
  let live = request.new() |> request.set_body(coerce(Nil))
  let resp = svc.handle(daemon, [], req, live)
  assert resp.status == 403

  let model_ctx =
    extension.ModelContext(
      home: "/tmp",
      session: "s",
      profile: "p",
      provider: "ext",
      model: "m",
      protocol: types.Responses,
      effort: None,
      fast: False,
      cyber_access: None,
      keys: key_environment.empty(),
      storage: declared,
    )
  let assert extension.FastUnknown(_) =
    extension.fast_mode(installed, model_ctx)
  let assert Error(_) = extension.cyber_catalog(installed, model_ctx)
  let assert Error(_) = extension.cyber_access(installed, model_ctx)
  let assert Error(_) = extension.upstream(installed, model_ctx)

  // Ensure none of the gated extension callbacks ran.
  assert process.receive(reached, 0) == Error(Nil)

  // rename_session_choices checks host vs owning-unbound vs bad arguments.
  let host_startup = extension.Startup(..startup, storage: host)
  let assert Ok(#(_, [])) = extension.install([], [], [], host_startup)
  let assert Error(_) =
    extension.rename_session_choices(declared, "old", "other")
  let assert Error(_) = extension.rename_session_choices(bound, "old", "ext")
  let assert Error(_) = extension.rename_session_choices(host, "ext", "ext")
  let assert Error(_) = extension.rename_session_choices(host, "", "ext")
  let assert Error(_) = extension.rename_session_choices(host, "old", "")
  let assert Ok(0) = extension.rename_session_choices(declared, "old", "ext")
  let assert Ok(0) = extension.rename_session_choices(host, "old", "ext")
  store.close(ledger)
}

pub fn peers_support_order_independent_lookup_denial_and_retain_test() -> Nil {
  let assert Ok(#(reg_ab, stop_ab)) = peers.start()
  let gateway =
    peers.DiscordGateway(
      attachment: fn(_) { Ok(#(None, "")) },
      allowed: fn(_, _, _, _, _) { Ok(True) },
      reply: fn(_, _, _, _, _) { Ok(Nil) },
    )
  let memory =
    peers.DiscordMemory(capture: fn(_) { Ok(True) }, wake: fn(_) { Nil })

  // Gateway first, then memory.
  let scoped_discord = peers.scope(reg_ab, "discord")
  let scoped_honcho = peers.scope(reg_ab, "honcho")
  let assert Ok(Nil) =
    peers.register(scoped_discord, peers.discord_gateway(), gateway)
  let assert Ok(Nil) =
    peers.register(scoped_honcho, peers.discord_memory(), memory)
  let assert Some(_) = peers.lookup(reg_ab, peers.discord_gateway())
  let assert Some(_) = peers.lookup(reg_ab, peers.discord_memory())

  // Retain prunes quarantined owner's registrations while keeping survivors.
  peers.retain(reg_ab, ["honcho"])
  let assert None = peers.lookup(reg_ab, peers.discord_gateway())
  let assert Some(_) = peers.lookup(reg_ab, peers.discord_memory())
  stop_ab()

  // Memory first, then gateway.
  let assert Ok(#(reg_ba, stop_ba)) = peers.start()
  let assert Ok(Nil) = peers.register(reg_ba, peers.discord_memory(), memory)
  let assert Ok(Nil) = peers.register(reg_ba, peers.discord_gateway(), gateway)
  let assert Some(_) = peers.lookup(reg_ba, peers.discord_memory())
  let assert Some(_) = peers.lookup(reg_ba, peers.discord_gateway())
  stop_ba()

  // Denied peers refuses register and lookup.
  let refused = peers.denied(fn() { "denied" })
  let assert Error("denied") =
    peers.register(refused, peers.discord_gateway(), gateway)
  let assert None = peers.lookup(refused, peers.discord_gateway())
  Nil
}

pub fn shared_python_modules_allow_shared_overlap_but_refuse_mixed_test() -> Nil {
  let shared_a =
    extension.Prepared(
      "alpha",
      extension.Managed(..extension.empty(), shared_python_modules: [
        "mcp",
        "helper_mod",
      ]),
    )
  let shared_b =
    extension.Prepared(
      "beta",
      extension.Managed(..extension.empty(), shared_python_modules: ["mcp"]),
    )
  let exclusive_c =
    extension.Prepared(
      "gamma",
      extension.Managed(..extension.empty(), python_modules: ["mcp"]),
    )
  let single_mixed =
    extension.Prepared(
      "solo",
      extension.Managed(
        ..extension.empty(),
        python_modules: ["mcp"],
        shared_python_modules: ["mcp"],
      ),
    )

  assert extension.module_clash([shared_a, shared_b]) == None
  let assert Some(_) = extension.module_clash([shared_a, exclusive_c])
  let assert Some(_) = extension.module_clash([single_mixed])
  Nil
}
