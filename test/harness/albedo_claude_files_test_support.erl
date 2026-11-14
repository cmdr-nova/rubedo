-module(albedo_claude_files_test_support).
-export([
    reader_failure_keeps_success/0,
    caller_death_stops_readers/0,
    busy_upload_does_not_block_requests/0,
    rejection_fences_late_upload/0,
    restart_expiry_and_quarantine/0,
    upload_limit_keeps_failures_inline/0,
    multipart_partial_success_and_restart_reuse/0,
    metadata_controls_inline_fallback/0,
    projection_snapshot_is_request_scoped/0,
    failed_persistence_keeps_new_handle_inline/0
]).

request(Images) -> {request, none, none, [{user_image, <<>>, Images}], none, none, none}.
image(Key, Read) -> {image, <<"image/png">>, {stored_data, Key, 4, Read}, 1, 1, 1}.

with_home(Run) ->
    Home = filename:join(
        "/tmp", "albedo-files-" ++ integer_to_list(erlang:unique_integer([positive]))
    ),
    ok = filelib:ensure_dir(filename:join(Home, "placeholder")),
    try
        Run(unicode:characters_to_binary(Home))
    after
        file:del_dir_r(Home)
    end.

reader_failure_keeps_success() ->
    with_home(fun(Home) ->
        albedo_sdk_io_test_support:with_responses(
            <<"ALBEDO_CLAUDE_FILES_FIXTURE">>,
            [{<<"/v1/files">>, 200, <<"{\"id\":\"file_good\"}">>}],
            fun(Endpoint) ->
                Good = image(<<"good">>, fun() -> {ok, <<"eA==">>} end),
                Bad = image(<<"bad">>, fun() -> error(reader_failed) end),
                nil = 'albedo@harness@extensions@claude@files':ensure(
                    Home,
                    {<<"authorization">>, <<"test">>},
                    <<"account">>,
                    Endpoint,
                    request([Bad, Good])
                ),
                {ok, Body} = 'albedo@harness@extensions@claude@files':source(
                    'albedo@harness@extensions@claude@files':snapshot(Home, <<"account">>),
                    element(3, Good)
                ),
                #{<<"file_id">> := <<"file_good">>} = json:decode(iolist_to_binary(Body)),
                nil
            end
        )
    end).

caller_death_stops_readers() ->
    with_home(fun(Home) ->
        Parent = self(),
        Ref = make_ref(),
        Read = fun() ->
            Parent ! {Ref, self()},
            receive
                continue -> {error, nil}
            end
        end,
        Caller = spawn(fun() ->
            'albedo@harness@extensions@claude@files':ensure(
                Home,
                {<<"authorization">>, <<"test">>},
                <<"account">>,
                <<"unused">>,
                request([image(<<"blocked">>, Read)])
            )
        end),
        try
            Worker =
                receive
                    {Ref, Pid} -> Pid
                after 2000 -> error(reader_not_started)
                end,
            Monitor = monitor(process, Worker),
            exit(Caller, kill),
            try
                receive
                    {'DOWN', Monitor, process, Worker, _} ->
                        %% A dead batch also releases the shared file mutex.
                        ensure(Home, <<"unused">>, []),
                        nil
                after 2000 -> error(reader_survived_caller)
                end
            after
                exit(Worker, kill),
                demonitor(Monitor, [flush])
            end
        after
            exit(Caller, kill)
        end
    end).

%% These interleavings use controlled image readers. The provider transport
%% cannot hold a session at exactly the cache-read/upload boundary.
busy_upload_does_not_block_requests() ->
    with_home(fun(Home) ->
        albedo_sdk_io_test_support:with_responses(
            <<"ALBEDO_CLAUDE_FILES_MERGE_FIXTURE">>,
            [{<<"/v1/files">>, 200, <<"{\"id\":\"file_shared\"}">>}],
            fun(Endpoint) ->
                Entry = #{<<"id">> => <<"file_cached">>, <<"bytes">> => 1},
                ok = file:write_file(
                    filename:join(Home, <<"claude-files.json">>),
                    json:encode(#{
                        <<"account">> => #{<<"cached">> => Entry},
                        <<"other">> => #{<<"cached">> => Entry}
                    })
                ),
                Parent = self(),
                First = spawn_monitor(fun() ->
                    Good = image(<<"first">>, fun() ->
                        Parent ! {reading, self()},
                        receive
                            continue -> {ok, <<"eA==">>}
                        end
                    end),
                    ensure(Home, Endpoint, [Good])
                end),
                Worker =
                    receive
                        {reading, Pid} -> Pid
                    after 2000 -> error(no_reader)
                    end,
                Second = spawn_monitor(fun() ->
                    ensure(Home, Endpoint, []),
                    ensure(Home, Endpoint, [image(<<"cached">>, fun() -> error(cached_read) end)]),
                    'albedo@harness@extensions@claude@files':ensure(
                        Home,
                        {<<"authorization">>, <<"test">>},
                        <<"other">>,
                        Endpoint,
                        request([])
                    ),
                    %% Busy optional uploads return inline, without starting a reader.
                    ensure(Home, Endpoint, [
                        image(<<"second">>, fun() -> error(busy_reader_started) end)
                    ]),
                    %% A sibling purge must survive the earlier batch's merge.
                    'albedo@harness@extensions@claude@files':reject(
                        Home, <<"other">>, <<"file_id">>
                    )
                end),
                try
                    joined(Second),
                    true = is_process_alive(Worker),
                    Worker ! continue,
                    joined(First),
                    #{<<"account">> := Entries, <<"other">> := Other} = cache(Home),
                    [<<"cached">>, <<"first">>] = lists:sort(maps:keys(Entries)),
                    0 = map_size(Other),
                    %% A later attempt can acquire the released upload slot.
                    ensure(Home, Endpoint, [image(<<"second">>, fun() -> {ok, <<"eA==">>} end)]),
                    {ok, _} = source(Home, <<"second">>),
                    nil
                after
                    stop(First),
                    stop(Second)
                end
            end
        )
    end).

rejection_fences_late_upload() ->
    lists:foreach(fun rejection_fences_late_upload/1, [purge, failed_purge, generation_loss]),
    nil.

rejection_fences_late_upload(Mode) ->
    with_home(fun(Home) ->
        albedo_sdk_io_test_support:with_responses(
            <<"ALBEDO_CLAUDE_FILES_REJECT_FIXTURE">>,
            [{<<"/v1/files">>, 200, <<"{\"id\":\"file_stale\"}">>}],
            fun(Endpoint) ->
                Parent = self(),
                Upload = spawn_monitor(fun() ->
                    ensure(Home, Endpoint, [
                        image(<<"stale">>, fun() ->
                            Parent ! {reading, self()},
                            receive
                                continue -> {ok, <<"eA==">>}
                            end
                        end)
                    ])
                end),
                Worker =
                    receive
                        {reading, Pid} -> Pid
                    after 2000 -> error(no_reader)
                    end,
                Path = filename:join(Home, <<"claude-files.json">>),
                Reject = spawn_monitor(fun() ->
                    case Mode of
                        generation_loss ->
                            %% Loss of generation storage cannot recreate an old ticket.
                            'albedo@harness@sdk@memo':remove(
                                'albedo@harness@sdk@memo':new(
                                    <<"albedo/harness/extensions/claude/files.generations">>,
                                    unused
                                ),
                                iolist_to_binary(json:encode([Home, <<"account">>]))
                            );
                        _ ->
                            case Mode of
                                failed_purge -> ok = file:write_file(Path, <<"unreadable JSON">>);
                                purge -> ok
                            end,
                            'albedo@harness@extensions@claude@files':reject(
                                Home, <<"account">>, <<"invalid file_id">>
                            )
                    end
                end),
                try
                    joined(Reject),
                    case Mode of
                        purge -> ok;
                        _ -> ok = file:write_file(Path, <<"{\"account\":{}}">>)
                    end,
                    Worker ! continue,
                    joined(Upload),
                    #{<<"account">> := Empty} = cache(Home),
                    0 = map_size(Empty),
                    {error, nil} = source(Home, <<"stale">>),
                    nil
                after
                    stop(Upload),
                    stop(Reject)
                end
            end
        )
    end).

restart_expiry_and_quarantine() ->
    with_home(fun(Home) ->
        Path = filename:join(Home, <<"claude-files.json">>),
        Entry = #{<<"id">> => <<"file_saved">>, <<"bytes">> => 1},
        ok = file:write_file(
            Path,
            json:encode(#{
                <<"account">> => #{
                    <<"fresh">> => Entry,
                    <<"expired">> => Entry#{<<"expires_at">> => 1},
                    <<"malformed_stamp">> => Entry#{<<"expires_at">> => 0}
                },
                <<"other">> => #{<<"fresh">> => Entry},
                <<"unknown">> => #{<<"nested">> => [1, true, null]}
            })
        ),
        %% A new caller has no process-local snapshot, as after a restart.
        joined(
            spawn_monitor(fun() ->
                {ok, _} = source(Home, <<"fresh">>),
                {error, nil} = source(Home, <<"expired">>),
                {ok, _} = source(Home, <<"malformed_stamp">>)
            end)
        ),
        nil = 'albedo@harness@extensions@claude@files':reject(
            Home, <<"account">>, <<"ordinary validation error">>
        ),
        {ok, _} = source(Home, <<"fresh">>),
        %% A sibling rejection must invalidate a previously read local snapshot.
        joined(
            spawn_monitor(fun() ->
                'albedo@harness@extensions@claude@files':reject(
                    Home, <<"account">>, <<"bad file_0 handle">>
                )
            end)
        ),
        {error, nil} = source(Home, <<"fresh">>),
        #{<<"unknown">> := #{<<"nested">> := [1, true, null]}} = cache(Home),
        nil = 'albedo@harness@extensions@claude@files':reject(
            Home, <<"account">>, <<"bad file_0 handle">>
        ),
        {error, nil} = source(Home, <<"fresh">>),
        #{<<"other">> := Other} = cache(Home),
        true = maps:is_key(<<"fresh">>, Other),
        %% Quarantine belongs to this home as well as this caller/account.
        with_home(fun(Another) ->
            ok = file:write_file(
                filename:join(Another, <<"claude-files.json">>),
                json:encode(#{<<"account">> => #{<<"fresh">> => Entry}})
            ),
            {ok, _} = source(Another, <<"fresh">>),
            nil
        end)
    end).

upload_limit_keeps_failures_inline() ->
    with_home(fun(Home) ->
        albedo_sdk_io_test_support:with_responses(
            <<"ALBEDO_CLAUDE_FILES_LIMIT_FIXTURE">>,
            [{<<"/v1/files">>, 500, <<"upload failed">>}],
            fun(Endpoint) ->
                Parent = self(),
                Images = [
                    image(integer_to_binary(N), fun() ->
                        Parent ! {reading, self()},
                        receive
                            continue -> {ok, <<"eA==">>}
                        end
                    end)
                 || N <- lists:seq(1, 5)
                ],
                Caller = spawn_monitor(fun() -> ensure(Home, Endpoint, Images) end),
                try
                    Workers = [
                        receive
                            {reading, Pid} -> Pid
                        after 2000 -> error(no_reader)
                        end
                     || _ <- lists:seq(1, 4)
                    ],
                    %% All four admitted readers are still blocked. A fifth
                    %% reader must not have entered the batch yet.
                    receive
                        {reading, _} -> error(unbounded_uploads)
                    after 0 -> ok
                    end,
                    lists:foreach(fun(Pid) -> Pid ! continue end, Workers),
                    receive
                        {reading, Last} -> Last ! continue
                    after 2000 -> error(no_fifth_reader)
                    end,
                    joined(Caller),
                    {error, nil} = source(Home, <<"1">>),
                    nil
                after
                    stop(Caller)
                end
            end
        )
    end).

ensure(Home, Endpoint, Images) ->
    'albedo@harness@extensions@claude@files':ensure(
        Home, {<<"authorization">>, <<"test">>}, <<"account">>, Endpoint, request(Images)
    ).
source(Home, Key) ->
    'albedo@harness@extensions@claude@files':source(
        'albedo@harness@extensions@claude@files':snapshot(Home, <<"account">>),
        {stored_data, Key, 4, fun() -> error(unexpected_read) end}
    ).
cache(Home) ->
    {ok, Bytes} = file:read_file(filename:join(Home, <<"claude-files.json">>)),
    json:decode(Bytes).
joined({Pid, Ref}) ->
    receive
        {'DOWN', Ref, process, Pid, normal} -> nil;
        {'DOWN', Ref, process, Pid, Reason} -> error({worker_failed, Reason})
    after 5000 -> error(worker_timeout)
    end.
stop({Pid, Ref}) ->
    exit(Pid, kill),
    demonitor(Ref, [flush]).

multipart_partial_success_and_restart_reuse() ->
    with_home(fun(Home) ->
        {ok, Listen} = gen_tcp:listen(0, [
            binary,
            {active, false},
            {packet, http_bin},
            {ip, {127, 0, 0, 1}}
        ]),
        {ok, {_, Port}} = inet:sockname(Listen),
        Endpoint = iolist_to_binary(["http://127.0.0.1:", integer_to_binary(Port)]),
        Server = spawn_monitor(fun() -> multipart_responses(Listen, 2) end),
        Good = image(<<"good">>, fun() -> {ok, <<"Z29vZA==">>} end),
        Bad = image(<<"bad">>, fun() -> {ok, <<"YmFk">>} end),
        try
            ensure(Home, Endpoint, [Good, Bad, Good]),
            joined(Server),
            {ok, Body} = source(Home, <<"good">>),
            #{<<"file_id">> := <<"file_uploaded">>} = json:decode(iolist_to_binary(Body)),
            {error, nil} = source(Home, <<"bad">>),
            #{<<"account">> := #{<<"good">> := Entry}} = cache(Home),
            #{<<"bytes">> := 4, <<"expires_at">> := Until} = Entry,
            true = Until > erlang:system_time(millisecond),
            %% Reuse in a fresh caller must not read the payload or contact an
            %% endpoint, and must observe the compatible on-disk format.
            joined(
                spawn_monitor(fun() ->
                    ensure(Home, <<"unreachable">>, [
                        image(<<"good">>, fun() -> error(cache_miss) end)
                    ]),
                    {ok, _} = source(Home, <<"good">>)
                end)
            ),
            %% File read/JSON failures fall back without overwriting the cache.
            ok = file:write_file(filename:join(Home, <<"claude-files.json">>), <<"broken">>),
            ensure(Home, Endpoint, [Good]),
            {error, nil} = source(Home, <<"good">>),
            {ok, <<"broken">>} = file:read_file(filename:join(Home, <<"claude-files.json">>)),
            nil
        after
            gen_tcp:close(Listen),
            stop(Server)
        end
    end).

multipart_responses(_, 0) ->
    nil;
multipart_responses(Listen, Count) ->
    {ok, Socket} = gen_tcp:accept(Listen, 3000),
    try
        {ok, {http_request, 'POST', {abs_path, <<"/v1/files">>}, _}} = gen_tcp:recv(
            Socket, 0, 3000
        ),
        Headers = upload_headers(Socket, []),
        <<"test">> = proplists:get_value(<<"authorization">>, Headers),
        <<"2023-06-01">> = proplists:get_value(<<"anthropic-version">>, Headers),
        <<"files-api-2025-04-14">> = proplists:get_value(<<"anthropic-beta">>, Headers),
        <<"multipart/form-data; boundary=", Boundary/binary>> = proplists:get_value(
            <<"content-type">>, Headers
        ),
        Size = binary_to_integer(proplists:get_value(<<"content-length">>, Headers)),
        ok = inet:setopts(Socket, [{packet, raw}]),
        {ok, Body} = gen_tcp:recv(Socket, Size, 3000),
        Prefix =
            <<"--", Boundary/binary,
                "\r\ncontent-disposition: form-data; name=\"file\"; filename=\"image.png\"\r\ncontent-type: image/png\r\n\r\n">>,
        Suffix = <<"\r\n--", Boundary/binary, "--\r\n">>,
        PrefixSize = byte_size(Prefix),
        <<Prefix:PrefixSize/binary, Content/binary>> = Body,
        {Status, Response} =
            case Content of
                <<"good", Suffix/binary>> ->
                    {200, <<"{\"id\":\"file_uploaded\",\"expires_at\":\"2999-01-01T00:00:00Z\"}">>};
                <<"bad", Suffix/binary>> ->
                    {500, <<"fixture upload failure">>}
            end,
        ok = gen_tcp:send(Socket, [
            "HTTP/1.1 ",
            integer_to_binary(Status),
            " Fixture\r\nContent-Length: ",
            integer_to_binary(byte_size(Response)),
            "\r\nConnection: close\r\n\r\n",
            Response
        ])
    after
        gen_tcp:close(Socket)
    end,
    multipart_responses(Listen, Count - 1).

upload_headers(Socket, Acc) ->
    case gen_tcp:recv(Socket, 0, 3000) of
        {ok, http_eoh} ->
            Acc;
        {ok, {http_header, _, Name, _, Value}} ->
            Key = string:lowercase(
                unicode:characters_to_binary(
                    case is_atom(Name) of
                        true -> atom_to_binary(Name);
                        false -> Name
                    end
                )
            ),
            upload_headers(Socket, [{Key, Value} | Acc])
    end.

%% The competing operation either settles (the old unlocked implementation)
%% or blocks on the cache mutex. Do not release the gated upload before that
%% boundary, otherwise a scheduling coincidence can hide the lost-update bug.
metadata_controls_inline_fallback() ->
    lists:foreach(
        fun({Response, Expected}) ->
            with_home(fun(Home) ->
                albedo_sdk_io_test_support:with_responses(
                    <<"ALBEDO_CLAUDE_FILES_METADATA_FIXTURE">>,
                    [{<<"/v1/files">>, 200, Response}],
                    fun(Endpoint) ->
                        ensure(Home, Endpoint, [
                            image(<<"metadata">>, fun() -> {ok, <<"eA==">>} end)
                        ]),
                        case {Expected, source(Home, <<"metadata">>)} of
                            {inline, {error, nil}} -> nil;
                            {cached, {ok, _}} -> nil
                        end
                    end
                )
            end)
        end,
        [
            {<<"{\"id\":\"\"}">>, inline},
            {<<"{\"id\":42}">>, inline},
            {<<"{\"id\":\"file_expired\",\"expires_at\":\"2000-01-01T00:00:00Z\"}">>, inline},
            {<<"{\"id\":\"file_numeric_expiry\",\"expires_at\":42}">>, cached},
            {<<"{\"id\":\"file_malformed_expiry\",\"expires_at\":\"invalid\"}">>, cached}
        ]
    ),
    nil.

failed_persistence_keeps_new_handle_inline() ->
    with_home(fun(Home) ->
        albedo_sdk_io_test_support:with_responses(
            <<"ALBEDO_CLAUDE_FILES_PERSISTENCE_FIXTURE">>,
            [{<<"/v1/files">>, 200, <<"{\"id\":\"file_unsaved\"}">>}],
            fun(Endpoint) ->
                %% Make atomic replacement fail after ensure has loaded the
                %% absent cache, but before it attempts to save its upload.
                Image = image(<<"unsaved">>, fun() ->
                    ok = file:make_dir(filename:join(Home, <<"claude-files.json">>)),
                    {ok, <<"eA==">>}
                end),
                ensure(Home, Endpoint, [Image]),
                {error, nil} = source(Home, <<"unsaved">>),
                true = filelib:is_dir(filename:join(Home, <<"claude-files.json">>)),
                nil
            end
        )
    end).

projection_snapshot_is_request_scoped() ->
    with_home(fun(Home) ->
        Path = filename:join(Home, <<"claude-files.json">>),
        ok = file:write_file(
            Path,
            json:encode(#{
                <<"account">> => #{
                    <<"cached">> =>
                        #{<<"id">> => <<"file_cached">>, <<"bytes">> => 1}
                }
            })
        ),
        Snapshot = 'albedo@harness@extensions@claude@files':snapshot(Home, <<"account">>),
        ok = file:delete(Path),
        Data = {stored_data, <<"cached">>, 4, fun() -> error(unexpected_read) end},
        %% Projection uses its captured map even after the file disappears.
        lists:foreach(
            fun(_) ->
                {ok, _} = 'albedo@harness@extensions@claude@files':source(Snapshot, Data)
            end,
            lists:seq(1, 100)
        ),
        %% The next request must reload, rather than retain a process-local map.
        {error, nil} = source(Home, <<"cached">>),
        nil
    end).
