-module(albedo_release_operations_test_ffi).
-export([exercise/0]).

exercise() ->
    Dir = filename:join(
        "/tmp",
        "albedo-release-operations-" ++
            integer_to_list(erlang:unique_integer([positive])) ++ "-" ++ os:getpid()
    ),
    ok = file:make_dir(Dir),
    Marker = filename:join(Dir, "marker"),
    Journal = filename:join(Dir, "journal"),
    try
        ok = file:write_file(Marker, <<"open\n">>),
        ok = file:write_file(Journal, <<"clean\n">>),
        ok = file:change_mode(Journal, 8#600),
        {ok, Gate} = albedo_release_operations:start_gate(Marker, Journal),
        {ok, Parent} = albedo_release_operations:acquire_on(Gate, <<"tool">>, undefined),
        {ok, <<"active-or-uncertain\n">>} = file:read_file(Journal),
        ok = file:write_file(Marker, <<"closed\n">>),
        {error, _} = albedo_release_operations:acquire_on(Gate, <<"tool">>, undefined),
        {ok, Child} = albedo_release_operations:acquire_on(Gate, <<"mcp">>, Parent),
        nil = albedo_release_operations:finish(Parent, true),
        {true, <<"closed">>, 1, false, true, false, [{<<"mcp">>, 1}]} =
            albedo_release_operations:status_on(Gate),
        nil = albedo_release_operations:finish(Child, true),
        {true, <<"closed">>, 0, false, true, true, []} =
            albedo_release_operations:status_on(Gate),
        {ok, <<"clean\n">>} = file:read_file(Journal),
        {error, _} = albedo_release_operations:acquire_on(Gate, <<"tool">>, Parent),
        ok = file:write_file(Marker, <<"open\n">>),
        Me = self(),
        Worker = spawn(fun() ->
            {ok, _} = albedo_release_operations:acquire_on(Gate, <<"honcho">>, undefined),
            Me ! acquired,
            receive
                never -> ok
            end
        end),
        receive
            acquired -> ok
        after 1000 -> error(worker_not_started)
        end,
        exit(Worker, kill),
        wait_uncertain(Gate, 100),
        ok = gen_server:stop(Gate),
        {ok, Restarted} = albedo_release_operations:start_gate(Marker, Journal),
        {true, <<"open">>, 0, true, true, false, []} =
            albedo_release_operations:status_on(Restarted),
        {ok, Further} = albedo_release_operations:acquire_on(Restarted, <<"tool">>, undefined),
        nil = albedo_release_operations:finish(Further, true),
        ok = file:write_file(Marker, <<"closed\n">>),
        {true, <<"closed">>, 0, true, true, false, []} =
            albedo_release_operations:status_on(Restarted),
        ok = gen_server:stop(Restarted),
        ok = file:delete(Journal),
        {ok, Missing} = albedo_release_operations:start_gate(Marker, Journal),
        {true, <<"closed">>, 0, true, false, false, []} =
            albedo_release_operations:status_on(Missing),
        {error, _} = albedo_release_operations:acquire_on(Missing, <<"tool">>, undefined),
        ok = gen_server:stop(Missing),
        nil
    after
        file:delete(Marker),
        file:delete(Journal),
        file:del_dir(Dir)
    end.

wait_uncertain(_, 0) ->
    error(worker_not_latched);
wait_uncertain(Gate, Attempts) ->
    case albedo_release_operations:status_on(Gate) of
        {true, <<"open">>, 0, true, true, false, []} ->
            ok;
        _ ->
            timer:sleep(10),
            wait_uncertain(Gate, Attempts - 1)
    end.
