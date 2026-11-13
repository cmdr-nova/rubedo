%% A job transfer ordered after shutdown cannot be scheduled reliably in E2E.
%% Drive the real driver loop; the real helper checks an absent process group.
-module(albedo_python_shutdown_support).
-export([late_job_and_failed_forget/0]).

late_job_and_failed_forget() ->
    Test = self(),
    RunDir = filename:join(
        <<"/tmp">>,
        iolist_to_binary([
            "albedo-shutdown-", os:getpid(), "-", integer_to_list(erlang:unique_integer([positive]))
        ])
    ),
    ok = file:make_dir(RunDir),
    Relay = spawn(fun relay/0),
    Driver = spawn(fun() ->
        Table = ets:new(shutdown_observation, [set]),
        Forget = fun() ->
            case get(forget_attempted) of
                undefined ->
                    put(forget_attempted, true),
                    {error, <<"injected forget failure">>};
                true ->
                    {ok, nil}
            end
        end,
        Own = fun(Groups) ->
            Test ! {owned, json:decode(Groups)},
            ok
        end,
        Link =
            {link, fun(_, _, _, _) -> ok end, fun(_) -> ok end, fun() -> [] end,
                fun(_) -> fresh end, fun(_, _, _, _) -> ok end, fun(_) -> ok end, Forget, Own,
                fun() -> ok end, fun(_) -> ok end},
        albedo_python:loop(#{
            port => Relay,
            kernel => <<"shutdown-test">>,
            target => none,
            groups => #{},
            remote => none,
            owner => Test,
            link => Link,
            out => 0,
            in => 0,
            kack => 0,
            acked => 0,
            kdropped => 0,
            flush => none,
            active => none,
            probe_timer => none,
            running => #{},
            cells => 0,
            busy => false,
            lost => false,
            kernel_bundle => none,
            stale => none,
            observation_table => Table,
            run_dir => RunDir
        })
    end),
    Mon = monitor(process, Driver),
    try
        {error, _} = albedo_python:stop(Driver),
        Owned =
            receive
                {owned, Groups} -> maps:is_key(<<"late">>, Groups)
            after 1000 -> false
            end,
        {ok, nil} = albedo_python:stop(Driver),
        receive
            {'DOWN', Mon, process, Driver, normal} -> Owned
        after 2000 -> false
        end
    after
        exit(Driver, kill),
        exit(Relay, kill),
        demonitor(Mon, [flush]),
        file:del_dir_r(RunDir)
    end.

relay() ->
    receive
        {Driver, {command, _}} ->
            Driver !
                {
                    self(),
                    {data,
                        iolist_to_binary(
                            json:encode(#{
                                seq => 1,
                                frame => #{
                                    type => <<"job_start">>,
                                    id => <<"late">>,
                                    pid => 2147483647,
                                    pgid => 2147483647
                                }
                            })
                        )}
                },
            Driver ! {self(), {exit_status, 0}},
            relay();
        {_, close} ->
            ok
    end.
