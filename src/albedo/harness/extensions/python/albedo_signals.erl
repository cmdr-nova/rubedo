%% One signal helper (albedo_signal.py --serve) for the daemon, started by
%% the first stop and ended after a quiet minute.
%%
%% A stop needs an interpreter that checks and ends process groups. Starting a
%% fresh one for every stop competes with the kernel boots that saturate the
%% machine during a burst, so while stops keep coming the daemon keeps one
%% running and sends it requests. The wait for an answer starts when the
%% helper has the request, so interpreter start has its own, longer budget.
-module(albedo_signals).
-export([request/2]).

-define(STARTUP_MS, 20000).
%% How long the helper waits for another request before it exits.
-define(IDLE_MS, 60000).

%% The helper's answer to one termination request (a JSON binary): its decoded
%% map, `{error, Reason}`, or `unavailable` when no helper can run, in which
%% case the caller starts a one-shot helper. `Wait` bounds the helper's work.
request(Request, Wait) -> request(Request, Wait, 1).

request(Request, Wait, Retries) ->
    case ensure() of
        {ok, Server} ->
            case call(Server, Request, Wait) of
                %% It exited, idle, as the request arrived: start another once.
                retry when Retries > 0 -> request(Request, Wait, Retries - 1);
                retry -> {error, <<"termination helper exited">>};
                Answer -> Answer
            end;
        error ->
            unavailable
    end.

ensure() ->
    case whereis(?MODULE) of
        undefined -> start();
        Server -> {ok, Server}
    end.

start() ->
    Parent = self(),
    Ref = make_ref(),
    {Pid, Mon} = spawn_monitor(fun() -> init(Parent, Ref) end),
    receive
        {Ref, started} ->
            demonitor(Mon, [flush]),
            {ok, Pid};
        {Ref, taken} ->
            demonitor(Mon, [flush]),
            ensure();
        {Ref, failed} ->
            demonitor(Mon, [flush]),
            error;
        {'DOWN', Mon, process, Pid, _} ->
            error
    after ?STARTUP_MS ->
        exit(Pid, kill),
        error
    end.

init(Parent, Ref) ->
    process_flag(trap_exit, true),
    try register(?MODULE, self()) of
        true -> open(Parent, Ref)
    catch
        error:badarg -> Parent ! {Ref, taken}
    end.

open(Parent, Ref) ->
    case albedo_python:local_paths() of
        {ok, {Python, Script}} ->
            Helper = filename:join(filename:dirname(Script), <<"albedo_signal.py">>),
            Executable = albedo_process_name:python(Python, "signal"),
            try
                open_port(
                    {spawn_executable, binary_to_list(Executable)},
                    [
                        binary,
                        exit_status,
                        use_stdio,
                        {line, 1048576},
                        {args, ["-u", binary_to_list(Helper), "--serve"]},
                        {env, albedo_python:clean_environment()}
                    ]
                )
            of
                Port ->
                    Parent ! {Ref, started},
                    loop(Port, false, 0, #{}, <<>>)
            catch
                _:_ -> Parent ! {Ref, failed}
            end;
        _ ->
            Parent ! {Ref, failed}
    end.

%% Ready is true once the helper printed its ready line; requests written
%% earlier wait in its stdin. Pending maps a request id to its caller.
loop(Port, Ready, Next, Pending, Partial) ->
    Idle =
        case map_size(Pending) of
            0 -> ?IDLE_MS;
            _ -> infinity
        end,
    receive
        {request, From, Ref, Request} ->
            Id = Next + 1,
            port_command(Port, [
                <<"{\"id\":">>,
                integer_to_binary(Id),
                <<",\"request\":">>,
                Request,
                $},
                $\n
            ]),
            Ready andalso (From ! {Ref, accepted}),
            loop(Port, Ready, Id, Pending#{Id => {From, Ref}}, Partial);
        {expired, Ref} ->
            Rest = maps:filter(fun(_, {_, R}) -> R =/= Ref end, Pending),
            %% A helper that overran its budget with nothing else in flight may
            %% be wedged: end it, and the next request starts another.
            case map_size(Rest) of
                0 -> stop(Port);
                _ -> loop(Port, Ready, Next, Rest, Partial)
            end;
        {Port, {data, {noeol, Part}}} ->
            loop(Port, Ready, Next, Pending, <<Partial/binary, Part/binary>>);
        {Port, {data, {eol, Line}}} ->
            handle(Port, Ready, Next, Pending, <<Partial/binary, Line/binary>>);
        {Port, {exit_status, _}} ->
            fail(Pending);
        {'EXIT', Port, _} ->
            fail(Pending);
        _ ->
            loop(Port, Ready, Next, Pending, Partial)
    after Idle -> stop(Port)
    end.

handle(Port, Ready, Next, Pending, Line) ->
    try json:decode(Line) of
        #{<<"ready">> := true} ->
            _ = [From ! {Ref, accepted} || _ := {From, Ref} <- Pending],
            loop(Port, true, Next, Pending, <<>>);
        #{<<"id">> := Id, <<"answer">> := Answer} ->
            case maps:take(Id, Pending) of
                {{From, Ref}, Rest} ->
                    From ! {Ref, {answer, Answer}},
                    loop(Port, Ready, Next, Rest, <<>>);
                error ->
                    loop(Port, Ready, Next, Pending, <<>>)
            end;
        _ ->
            loop(Port, Ready, Next, Pending, <<>>)
    catch
        _:_ -> loop(Port, Ready, Next, Pending, <<>>)
    end.

%% The helper ended: every caller still waiting hears that, and the next
%% request starts a new one.
fail(Pending) ->
    _ = [From ! {Ref, exited} || _ := {From, Ref} <- Pending],
    ok.

stop(Port) ->
    Os =
        case erlang:port_info(Port, os_pid) of
            {os_pid, N} -> N;
            _ -> undefined
        end,
    catch port_close(Port),
    _ = Os =:= undefined orelse os:cmd("kill -9 " ++ integer_to_list(Os)),
    ok.

call(Server, Request, Wait) ->
    Ref = make_ref(),
    Mon = monitor(process, Server),
    Server ! {request, self(), Ref, Request},
    Result =
        receive
            {Ref, accepted} -> answered(Server, Ref, Mon, Wait);
            {Ref, Reply} -> reply(Reply);
            {'DOWN', Mon, process, Server, _} -> retry
        after ?STARTUP_MS ->
            Server ! {expired, Ref},
            {error, <<"termination helper did not start">>}
        end,
    demonitor(Mon, [flush]),
    Result.

answered(Server, Ref, Mon, Wait) ->
    receive
        {Ref, Reply} -> reply(Reply);
        {'DOWN', Mon, process, Server, _} -> {error, <<"termination helper exited">>}
    after Wait ->
        Server ! {expired, Ref},
        {error, <<"termination helper timed out">>}
    end.

reply({answer, Answer}) -> Answer;
reply(exited) -> {error, <<"termination helper exited">>}.
