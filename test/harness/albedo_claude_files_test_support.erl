-module(albedo_claude_files_test_support).
-export([reader_failure_keeps_success/0, caller_death_stops_readers/0]).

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
                nil = albedo_claude_files:ensure(
                    Home,
                    {<<"authorization">>, <<"test">>},
                    <<"account">>,
                    Endpoint,
                    request([Bad, Good])
                ),
                {ok, Body} = albedo_claude_files:file_source(Home, <<"account">>, element(3, Good)),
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
            albedo_claude_files:ensure(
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
                    {'DOWN', Monitor, process, Worker, _} -> nil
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
