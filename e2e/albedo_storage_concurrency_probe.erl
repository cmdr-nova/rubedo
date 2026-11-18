%% Hold a real connection until the HTTP scenario explicitly releases it.
-module(albedo_storage_concurrency_probe).
-export([
    idle_report/1,
    hold_snapshot/1,
    hold_writer/1,
    release/0,
    reader_cache_growth/0,
    hold_writer_tick/1,
    hold_readers/1,
    kernel_waiting/1,
    queued/2,
    fill_wal/0,
    tiny_write/1,
    wal_path/0,
    grow_wal/0,
    pulse/0
]).

hold_snapshot(Path) -> start(snapshot, Path).
hold_readers(Path) -> start(readers, Path).
hold_writer(Path) -> start(writer, Path).

start(Kind, Path) ->
    Parent = self(),
    {Pid, Monitor} = spawn_monitor(fun() -> gate(Kind, Path, Parent) end),
    true = register(albedo_storage_concurrency_gate, Pid),
    receive
        {ready, Pid} ->
            demonitor(Monitor, [flush]),
            <<"ready">>;
        {'DOWN', Monitor, process, Pid, Reason} ->
            error({gate_failed, Reason})
    after 10000 ->
        exit(Pid, kill),
        error(gate_start_timeout)
    end.

release() ->
    case whereis(albedo_storage_concurrency_gate) of
        undefined ->
            <<"absent">>;
        Pid ->
            Pid ! release,
            <<"released">>
    end.

gate(Kind, Path, Parent) ->
    Gate = self(),
    Ref = make_ref(),
    Ledger = ledger(),
    Callback = fun(Db) ->
        {ok, nil} = 'albedo_sdk@store':exec(Db, <<"SELECT COUNT(*) FROM sessions">>),
        Gate ! {entered, self()},
        receive
            {release, Ref} -> nil
        after 60000 -> error(gate_timeout)
        end
    end,
    Count =
        case Kind of
            readers -> 4;
            _ -> 1
        end,
    Workers = [
        spawn_monitor(fun() -> run(Kind, Ledger, Callback) end)
     || _ <- lists:seq(1, Count)
    ],
    Owners = [
        receive
            {entered, Owner} -> Owner;
            {'DOWN', _, process, _, Reason} -> error({callback_failed, Reason})
        end
     || _ <- Workers
    ],
    ok = file:write_file(Path, <<"ready\n">>),
    Parent ! {ready, self()},
    receive
        release -> [Owner ! {release, Ref} || Owner <- Owners]
    end,
    [
        receive
            {'DOWN', Monitor, process, Worker, normal} -> ok;
            {'DOWN', Monitor, process, Worker, Reason1} -> error({callback_failed, Reason1})
        end
     || {Worker, Monitor} <- Workers
    ],
    file:delete(Path).

run(readers, Ledger, Callback) ->
    'albedo_sdk@store':snapshot(Ledger, Callback);
run(snapshot, Ledger, Callback) ->
    'albedo_sdk@store':snapshot(Ledger, Callback);
run(writer, Ledger, Callback) ->
    Released = <<"writer gate released">>,
    'albedo_sdk@store':query(Ledger, fun(Db) ->
        %% A queued run may already share a batch transaction. The Gleam owner
        %% chooses a nested savepoint and rolls back only this gate's update.
        {error, Released} = 'albedo_sdk@store':transaction(Db, fun() ->
            {ok, nil} = 'albedo_sdk@store':exec(
                Db, <<"UPDATE sessions SET title='uncommitted storage gate'">>
            ),
            Callback(Db),
            {error, Released}
        end)
    end).

%% Measure cache growth after schema loading, not the writer's fixture allocation.
reader_cache_growth() ->
    Ledger = ledger(),
    {ok, nil} = 'albedo_sdk@store':query(Ledger, fun(Db) ->
        'albedo_sdk@store':exec(
            Db,
            <<"CREATE TABLE storage_cache_fixture(payload BLOB); WITH RECURSIVE ids(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM ids WHERE x<100000) INSERT INTO storage_cache_fixture SELECT zeroblob(128) FROM ids;">>
        )
    end),
    [
        begin
            {ok, _} = 'albedo_sdk@store':snapshot(Ledger, fun(Db) ->
                sqlight_ffi:query(<<"SELECT name FROM sqlite_schema">>, Db, [])
            end)
        end
     || _ <- lists:seq(1, 12)
    ],
    #{pagecache_overflow := #{used := Before}} = esqlite3:status(),
    [
        begin
            {ok, [{12800000}]} = 'albedo_sdk@store':snapshot(Ledger, fun(Db) ->
                sqlight_ffi:query(
                    <<"SELECT SUM(length(payload)) FROM storage_cache_fixture">>, Db, []
                )
            end)
        end
     || _ <- lists:seq(1, 12)
    ],
    #{pagecache_overflow := #{used := After}} = esqlite3:status(),
    json:encode(#{before => Before, after_read => After, growth => After - Before}).

hold_writer_tick(Path) ->
    _ = hold_writer(Path),
    [Name] = [
        Candidate
     || Candidate <- registered(),
        lists:prefix("albedo_registry", atom_to_list(Candidate))
    ],
    Subject = 'gleam@erlang@process':named_subject(Name),
    'gleam@erlang@process':send(Subject, schedule_tick),
    <<"queued">>.

ledger() ->
    [Name] = [
        Candidate
     || Candidate <- registered(),
        lists:prefix("albedo_registry", atom_to_list(Candidate))
    ],
    Registry = 'gleam@erlang@process':named_subject(Name),
    {ok, Runtime} = 'albedo@session@registry':host(Registry),
    'albedo@runtime':ledger(Runtime).

%% Exercise the maintenance read that must not block later capture/status reads.
idle_report(Id) ->
    {some, Session} = 'albedo@session':live(Id),
    _ = 'albedo@session':report(Session),
    <<"reported">>.

%% Wait for the real port owner to enter its durable host-call claim.
kernel_waiting(Kernel) ->
    await_kernel(Kernel, erlang:monotonic_time(millisecond) + 10000).

await_kernel(Kernel, Deadline) ->
    Waiting = [
        Pid
     || Pid <- processes(),
        proc_lib:get_label(Pid) =:= {albedo_kernel, Kernel},
        {current_stacktrace, Stack} <- [process_info(Pid, current_stacktrace)],
        lists:any(fun({Module, _, _, _}) -> Module =:= 'albedo_sdk@store' end, Stack)
    ],
    case Waiting of
        [_] ->
            <<"waiting">>;
        [] ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> receive
                    after 10 -> await_kernel(Kernel, Deadline)
                    end;
                false -> error(kernel_did_not_wait_for_writer)
            end
    end.

%% Wait until Count runs whose callback names Pattern are queued behind the
%% held writer.
queued(Pattern, Count) ->
    await_queued(
        'albedo_sdk@store':owner(ledger()),
        Pattern,
        Count,
        erlang:monotonic_time(millisecond) + 10000
    ).

await_queued(Writer, Pattern, Count, Deadline) ->
    {messages, Messages} = process_info(Writer, messages),
    %% A subject's message arrives as {Tag, Message}.
    Queued = [
        Callback
     || {_, Run} <- Messages,
        is_tuple(Run),
        element(1, Run) =:= run,
        Callback <- [element(3, Run)],
        binary:match(Callback, Pattern) =/= nomatch
    ],
    case length(Queued) >= Count of
        true ->
            <<"queued">>;
        false ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> receive
                    after 10 -> await_queued(Writer, Pattern, Count, Deadline)
                    end;
                false -> error({never_queued, Pattern, length(Queued)})
            end
    end.

%% Leave enough frames for the next tiny commit to cross SQLite's default
%% auto-checkpoint threshold, preserving the product's connection setting.
fill_wal() ->
    'albedo_sdk@store':query(ledger(), fun(Db) ->
        {ok, [{Automatic}]} = sqlight_ffi:query(<<"PRAGMA wal_autocheckpoint">>, Db, []),
        {ok, nil} = 'albedo_sdk@store':exec(
            Db,
            <<"PRAGMA wal_autocheckpoint=0; CREATE TABLE storage_sync_fixture(payload BLOB); INSERT INTO storage_sync_fixture VALUES(zeroblob(5000000));">>
        ),
        {ok, nil} = 'albedo_sdk@store':exec(
            Db, iolist_to_binary([<<"PRAGMA wal_autocheckpoint=">>, integer_to_binary(Automatic)])
        ),
        <<"filled">>
    end).

tiny_write(Path) ->
    Ledger = ledger(),
    spawn(fun() ->
        {ok, nil} = 'albedo_sdk@store':write(
            Ledger,
            <<"INSERT INTO storage_sync_fixture VALUES(zeroblob(1))">>,
            []
        ),
        ok = file:write_file(Path, <<"committed">>)
    end),
    <<"started">>.

wal_path() ->
    'albedo_sdk@store':snapshot(ledger(), fun(Db) ->
        {ok, [{Path}]} = sqlight_ffi:query(
            <<"SELECT file FROM pragma_database_list WHERE name='main'">>, Db, []
        ),
        <<Path/binary, "-wal">>
    end).

grow_wal() ->
    {ok, nil} = 'albedo_sdk@store':write(
        ledger(),
        <<"INSERT INTO storage_sync_fixture VALUES(zeroblob(5000000))">>,
        []
    ),
    <<"grew">>.

pulse() ->
    {ok, nil} = 'albedo_sdk@store':write(
        ledger(),
        <<"INSERT INTO storage_sync_fixture VALUES(zeroblob(1))">>,
        []
    ),
    <<"committed">>.
