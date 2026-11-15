%% Fault-inject helper evidence and checked-stop failure at real native
%% ownership boundaries; daemon E2E cannot choose these internal outcomes.
-module(albedo_python_cleanup_test_support).
-export([cleanup_failures/0]).

cleanup_failures() ->
    Copies = [{albedo_python, albedo_python_cleanup_copy}],
    lists:foreach(
        fun({Source, Copy}) ->
            File = "src/albedo/harness/kernel/" ++ atom_to_list(Source) ++ ".erl",
            {ok, Forms} = epp:parse_file(File, [], []),
            Renamed = [
                case Form of
                    {attribute, Line, module, _} -> {attribute, Line, module, Copy};
                    _ -> Form
                end
             || Form <- Forms
            ],
            {ok, Copy, Code} = compile:forms(Renamed, [binary, export_all, nowarn_export_all]),
            {module, Copy} = code:load_binary(Copy, File, Code)
        end,
        Copies
    ),
    try
        retained_jobs(),
        retry_spare(),
        dead_custodian(),
        failed_fork(),
        true
    after
        lists:foreach(
            fun({_, Copy}) ->
                code:purge(Copy),
                code:delete(Copy)
            end,
            Copies
        )
    end.

retained_jobs() ->
    Group = #{pid => 2147483647, pgid => 2147483647, leader => nil},
    Link =
        {link, fun(_, _, _, _) -> ok end, fun(_) -> ok end, fun() -> [] end, fun(_) -> fresh end,
            fun(_, _, _, _) -> ok end, fun(_) -> ok end, fun() -> {ok, nil} end,
            fun(_) -> error(ownership_was_replaced) end, fun() -> ok end, fun(_) -> ok end},
    State = #{
        owner => self(),
        lost => true,
        groups => #{<<"missing">> => Group},
        link => Link,
        run_dir => <<"/tmp/missing-cleanup-test">>
    },
    Kept = albedo_python_cleanup_copy:record_lost(State, {unconfirmed_cleanup, <<"missing">>, []}),
    [#{label := <<"job missing">>, pid := 2147483647}] =
        albedo_python_cleanup_copy:job_specs(maps:get(groups, Kept)),
    {unconfirmed_cleanup, _} = albedo_python_cleanup_copy:termination_outcome(
        [<<"kernel">>],
        [#{<<"label">> => <<"kernel">>, <<"gone">> => false, <<"signals">> => 17}]
    ),
    ok.

%% An adoption whose cleanup fails keeps the custodian for a stop that
%% retries the cleanup. The spare's program reads the adoption line and exits,
%% so the adoption finds no kernel socket.
retry_spare() ->
    Attempts = atomics:new(1, []),
    Cleanup = fun(_) ->
        case atomics:add_get(Attempts, 1, 1) of
            1 -> {error, <<"injected cleanup failure">>};
            _ -> {ok, nil}
        end
    end,
    Open = fun() ->
        open_port(
            {spawn_executable, os:find_executable("head")},
            [binary, {line, 1048576}, use_stdio, eof, {args, ["-n", "1"]}]
        )
    end,
    Handle = 'albedo@harness@kernel@spare':hold(self(), Open, #{}, Cleanup),
    {spare, Pid, _, _, _} = Handle,
    Monitor = monitor(process, Pid),
    try
        unconfirmed = 'albedo@harness@kernel@spare':adopt(
            Handle, spec(<<"/tmp/absent-cleanup-socket">>)
        ),
        true = is_process_alive(Pid),
        true = 'albedo@harness@kernel@spare':current(Handle),
        {ok, nil} = 'albedo@harness@kernel@spare':stop(Handle),
        receive
            {'DOWN', Monitor, process, Pid, normal} -> ok
        after 5000 -> error(custodian_survived_stop)
        end,
        {ok, nil} = 'albedo@harness@kernel@spare':stop(Handle),
        2 = atomics:get(Attempts, 1)
    after
        exit(Pid, kill),
        demonitor(Monitor, [flush])
    end.

dead_custodian() ->
    {Pid, Monitor} = spawn_monitor(fun() -> ok end),
    receive
        {'DOWN', Monitor, process, Pid, _} -> ok
    end,
    Settled = atomics:new(1, []),
    Cleanup = fun(#{identity := retained}) ->
        case get(dead_cleanup_attempted) of
            undefined ->
                put(dead_cleanup_attempted, true),
                {error, <<"not confirmed">>};
            true ->
                atomics:put(Settled, 1, 1),
                {ok, nil}
        end
    end,
    Handle = {spare, Pid, Settled, #{identity => retained}, Cleanup},
    {error, <<"not confirmed">>} = 'albedo@harness@kernel@spare':stop(Handle),
    {ok, nil} = 'albedo@harness@kernel@spare':stop(Handle),
    {ok, nil} = 'albedo@harness@kernel@spare':stop(Handle),
    erase(dead_cleanup_attempted),
    ok.

failed_fork() ->
    Path = "/tmp/albedo-fork-cleanup-" ++ os:getpid(),
    {ok, Listener} = gen_tcp:listen(0, [
        local,
        {ifaddr, {local, Path}},
        binary,
        {packet, line},
        {active, false}
    ]),
    Server = spawn(fun() ->
        {ok, Socket} = gen_tcp:accept(Listener),
        ok = gen_tcp:send(Socket, <<"{\"ready\":\"bundle\",\"pid\":2147483647}\n">>),
        {ok, _} = gen_tcp:recv(Socket, 0, 5000),
        gen_tcp:close(Socket)
    end),
    try
        unconfirmed = 'albedo@harness@kernel@spare':forked_adopt(
            list_to_binary(Path),
            spec(<<"/tmp/absent-fork-kernel">>),
            fun(_) -> {error, <<"injected cleanup failure">>} end,
            fun(#{<<"pid">> := 2147483647}) ->
                put(fork_identity, recorded),
                {ok, nil}
            end
        ),
        recorded = erase(fork_identity),
        3 = 'albedo@harness@kernel@launch':start(
            false,
            none,
            fun() -> unconfirmed end,
            fun(_) -> error(unexpected_adoption) end,
            fun() -> error(unconfirmed_fork_started_another_kernel) end
        )
    after
        exit(Server, kill),
        gen_tcp:close(Listener),
        file:delete(Path)
    end.

spec(RunDir) -> {spec, <<"/tmp">>, RunDir, <<>>, <<"test">>}.
