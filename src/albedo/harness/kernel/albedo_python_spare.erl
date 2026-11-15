%% Native ownership of single-use spare channels and the daemon zygote.
%% Cleanup is supplied by the kernel's checked process-stop owner. No protocol
%% state or runtime pool accounting lives here.
-module(albedo_python_spare).
-export([start/2, stop/1, current/1, fork/3, adopt/2]).

-define(STARTUP_TIMEOUT, 120000).
-define(HELPER_WAIT, 4000).
-define(SOCKET, "kernel.sock").
-define(ZYGOTE_IDLE_MS, 60000).

%% A custodian owns the launcher until a detached spare is adopted or stopped.
start(Owner, Cleanup) ->
    Parent = self(),
    Ref = make_ref(),
    {Pid, Mon} = spawn_monitor(fun() -> spare_start(Owner, Parent, Ref, Cleanup) end),
    receive
        {Ref, Result} ->
            demonitor(Mon, [flush]),
            Result;
        {'DOWN', Mon, process, Pid, Reason} ->
            {error, {unavailable, detail(Reason)}}
    after ?STARTUP_TIMEOUT ->
        Pid ! stop,
        demonitor(Mon, [flush]),
        {error, {unavailable, <<"spare startup timed out">>}}
    end.

%% The handle retains checked identity if the custodian dies. Only that
%% custodian publishes adoption. A stop caller can confirm cleanup after its
%% death. The completion marker is reclaimed with the handle.
current({spare, {Pid, Settled, _, _}}) ->
    atomics:get(Settled, 1) =:= 0 andalso is_process_alive(Pid);
current({spare, Pid}) ->
    is_process_alive(Pid).

stop({spare, {Pid, Settled, Fields, Cleanup}}) ->
    case atomics:get(Settled, 1) of
        1 ->
            {ok, nil};
        _ ->
            case spare_request(Pid, stop) of
                {error, custodian_lost} ->
                    case atomics:get(Settled, 1) of
                        1 -> {ok, nil};
                        _ -> Cleanup(Fields)
                    end;
                Result ->
                    Result
            end
    end;
stop({spare, Pid}) ->
    case spare_request(Pid, stop) of
        {error, custodian_lost} -> {error, <<"spare cleanup owner was lost">>};
        Result -> Result
    end.

spare_request(Pid, Request) ->
    Alias = alias(),
    Mon = monitor(process, Pid),
    Pid ! {spare_call, Alias, Mon, Request},
    Result =
        receive
            {Mon, Reply} -> Reply;
            {'DOWN', Mon, process, Pid, _} -> {error, custodian_lost}
        after ?STARTUP_TIMEOUT + ?HELPER_WAIT -> {error, <<"spare did not answer">>}
        end,
    unalias(Alias),
    demonitor(Mon, [flush]),
    Result.

spare_start(Owner, Parent, Ref, Cleanup) ->
    process_flag(trap_exit, true),
    Watch = monitor(process, Owner),
    Ready =
        case zygote_path(Owner) of
            {ok, Path} ->
                case spare_ready(spare_connect(Path), Watch, Owner) of
                    stale ->
                        spare_ready(spare_port(), Watch, Owner);
                    {error, Failed} ->
                        log({zygote_fork_failed, Failed}),
                        spare_ready(spare_port(), Watch, Owner);
                    Forked ->
                        Forked
                end;
            none ->
                spare_ready(spare_port(), Watch, Owner)
        end,
    case Ready of
        {ok, Chan, Fields = #{<<"pid">> := Pid}} ->
            albedo_process:label(<<"albedo_spare">>, integer_to_binary(Pid)),
            Settled = atomics:new(1, []),
            Checked = fun(Value) ->
                case Cleanup(Value) of
                    {ok, nil} = Done ->
                        atomics:put(Settled, 1, 1),
                        Done;
                    CleanupError ->
                        CleanupError
                end
            end,
            Parent ! {Ref, {ok, {spare, {self(), Settled, Fields, Checked}}}},
            spare_wait(Chan, Watch, Fields, Checked, Settled);
        {error, Reason} ->
            Parent ! {Ref, {error, Reason}};
        owner_down ->
            ok
    end.

%% A spare's stdio is a port to a fresh interpreter, or a connection to a
%% child the zygote forked for it; both carry the same lines.
spare_port() ->
    case 'albedo@harness@kernel@python_tree':paths() of
        {error, Reason} ->
            {error, Reason};
        {ok, {Python, Bridge}} ->
            Script = filename:join(filename:dirname(Bridge), <<"albedo_spare.py">>),
            Executable = albedo_process_name:python(Python, "spare"),
            %% No exit_status: with it, erts holds the eof until the process exits.
            {ok,
                open_port(
                    {spawn_executable, binary_to_list(Executable)},
                    [
                        binary,
                        {line, 1048576},
                        use_stdio,
                        eof,
                        hide,
                        {args, ["-u", binary_to_list(Script), os:getenv("ALBEDO_HOME", "")]},
                        {env, 'albedo@harness@kernel@environment':clean()}
                    ]
                )}
    end.

spare_connect(Path) ->
    case
        gen_tcp:connect(
            {local, Path},
            0,
            [local, binary, {packet, line}, {buffer, 1048576}, {active, true}],
            1000
        )
    of
        {ok, Socket} -> {ok, Socket};
        {error, Reason} -> {error, {unavailable, detail(Reason)}}
    end.

spare_ready({error, Reason}, _, _) ->
    {error, Reason};
spare_ready({ok, Chan}, Watch, Owner) ->
    Line =
        receive
            {Chan, {data, {eol, Data}}} -> {line, Data};
            {tcp, Chan, Data} -> {line, string:trim(Data, trailing, "\n")};
            {Chan, eof} -> closed;
            {tcp_closed, Chan} -> closed;
            {'DOWN', Watch, process, Owner, _} -> owner_down
        after ?STARTUP_TIMEOUT -> timeout
        end,
    case Line of
        {line, Text} ->
            case
                try
                    json:decode(Text)
                catch
                    _:_ -> #{}
                end
            of
                Ready = #{<<"ready">> := Bundle, <<"pid">> := Pid} when
                    is_binary(Bundle), is_integer(Pid), Pid > 1
                ->
                    {ok, Chan, Ready};
                %% A zygote whose bundle changed refuses the fork and exits.
                #{<<"stale">> := _} ->
                    chan_close(Chan),
                    stale;
                _ ->
                    chan_close(Chan),
                    {error, {unavailable, <<"invalid spare readiness">>}}
            end;
        closed ->
            chan_close(Chan),
            {error, {unavailable, <<"spare exited before imports completed">>}};
        timeout ->
            chan_close(Chan),
            {error, {unavailable, <<"spare imports timed out">>}};
        owner_down ->
            chan_close(Chan),
            owner_down
    end.

%% A gen_tcp socket is a port too, so only the driver tells them apart.
chan_send(Chan, Data) ->
    case socket_chan(Chan) of
        true -> gen_tcp:send(Chan, Data);
        false -> port_command(Chan, Data)
    end.

chan_close(Chan) ->
    case socket_chan(Chan) of
        true -> gen_tcp:close(Chan);
        false -> catch port_close(Chan)
    end.

socket_chan(Chan) -> erlang:port_info(Chan, name) =:= {name, "tcp_inet"}.

spare_wait(Chan, Watch, Fields, Cleanup, Settled) ->
    receive
        {spare_call, From, Ref, stop} ->
            case spare_cleanup(Chan, Fields, Cleanup) of
                {ok, nil} ->
                    From ! {Ref, {ok, nil}};
                Error ->
                    From ! {Ref, Error},
                    spare_failed(Chan, Watch, Fields, Cleanup)
            end;
        {spare_call, From, Ref, {adopt, Spec}} ->
            chan_send(Chan, adoption(Spec)),
            Result = adoption_result(Chan, Watch, Fields, maps:get(run_dir, Spec), Cleanup),
            case Result of
                {ok, nil} -> atomics:put(Settled, 1, 1);
                _ -> ok
            end,
            From ! {Ref, Result},
            case atomics:get(Settled, 1) of
                1 -> ok;
                _ -> spare_failed(Chan, Watch, Fields, Cleanup)
            end;
        stop ->
            retire(Chan, Watch, Fields, Cleanup);
        {'DOWN', Watch, process, _, _} ->
            retire(Chan, Watch, Fields, Cleanup);
        {Chan, eof} ->
            retire(Chan, Watch, Fields, Cleanup);
        {tcp_closed, Chan} ->
            retire(Chan, Watch, Fields, Cleanup);
        {'EXIT', Chan, _} ->
            retire(Chan, Watch, Fields, Cleanup)
    end.

retire(Chan, Watch, Fields, Cleanup) ->
    case spare_cleanup(Chan, Fields, Cleanup) of
        {ok, nil} ->
            ok;
        Failed ->
            log({spare_cleanup_failed, Failed}),
            spare_failed(Chan, Watch, Fields, Cleanup)
    end.

%% An uncertain spare is consumed, but its identity remains available to stop.
spare_failed(Chan, Watch, Fields, Cleanup) ->
    receive
        {spare_call, From, Ref, stop} ->
            Result = spare_cleanup(Chan, Fields, Cleanup),
            From ! {Ref, Result},
            case Result of
                {ok, nil} -> ok;
                _ -> spare_failed(Chan, Watch, Fields, Cleanup)
            end;
        {spare_call, From, Ref, {adopt, _}} ->
            From ! {Ref, {error, <<"spare cleanup is unconfirmed">>}},
            spare_failed(Chan, Watch, Fields, Cleanup);
        stop ->
            retire(Chan, Watch, Fields, Cleanup);
        {'DOWN', Watch, process, _, _} ->
            retire(Chan, Watch, Fields, Cleanup);
        _ ->
            spare_failed(Chan, Watch, Fields, Cleanup)
    end.

%% The adopted kernel closes its stdout once its socket listens; a spare that
%% died closes it too, so the socket decides.
adoption_result(Chan, Watch, Fields, RunDir, Cleanup) ->
    receive
        {Chan, {data, _}} ->
            adoption_result(Chan, Watch, Fields, RunDir, Cleanup);
        {tcp, Chan, _} ->
            adoption_result(Chan, Watch, Fields, RunDir, Cleanup);
        Closed when Closed =:= {Chan, eof}; Closed =:= {tcp_closed, Chan} ->
            Socket = <<RunDir/binary, "/", ?SOCKET>>,
            case gen_tcp:connect({local, Socket}, 0, [local], 1000) of
                {ok, Connection} ->
                    gen_tcp:close(Connection),
                    chan_close(Chan),
                    {ok, nil};
                {error, _} ->
                    case spare_cleanup(Chan, Fields, Cleanup) of
                        {ok, nil} -> {error, lost};
                        Error -> Error
                    end
            end;
        {'DOWN', Watch, process, _, _} ->
            adoption_failed(Chan, Fields, Cleanup, <<"spare owner stopped">>)
    after ?STARTUP_TIMEOUT ->
        adoption_failed(Chan, Fields, Cleanup, <<"spare adoption timed out">>)
    end.

adoption_failed(Chan, Fields, Cleanup, Reason) ->
    case spare_cleanup(Chan, Fields, Cleanup) of
        {ok, nil} -> {error, lost};
        {error, Failure} -> {error, {Reason, Failure}}
    end.

spare_cleanup(Chan, Fields, Cleanup) ->
    chan_close(Chan),
    Cleanup(Fields).

%% Adoption consumes eligibility. Failed cleanup retains the custodian for
%% stop. Only confirmed loss permits a fresh launch.
adopt({spare, {Pid, Settled, _, _}}, Spec) ->
    case atomics:get(Settled, 1) of
        1 -> missing;
        _ -> adopt({spare, Pid}, Spec)
    end;
adopt({spare, Pid}, Spec) ->
    case spare_request(Pid, {adopt, Spec}) of
        {ok, nil} -> ready;
        {error, lost} -> missing;
        {error, _} -> unconfirmed
    end.

%% The one line a spare adopts: the session's identity and the environment a
%% launched kernel gets, the daemon's with clean_environment/0 applied.
adoption(Spec) ->
    Changes = 'albedo@harness@kernel@environment':clean(),
    Inherited = [
        {Name, Value}
     || Entry <- os:getenv(),
        [Name, Value] <- [string:split(Entry, "=")],
        not lists:keymember(Name, 1, Changes)
    ],
    Environment = maps:from_list([
        {unicode:characters_to_binary(Name), unicode:characters_to_binary(Value)}
     || {Name, Value} <- Inherited ++ Changes, Value =/= false
    ]),
    [json:encode(Spec#{environment => Environment}), $\n].

%% A cold open can adopt a fork from the existing zygote. Cold fallback requires
%% an unavailable zygote or confirmed cleanup, never an uncertain adoption.
fork(S, Cleanup, Remember) ->
    case whereis(albedo_zygote) of
        undefined ->
            missing;
        Holder ->
            Alias = alias(),
            Mon = monitor(process, Holder),
            Holder ! {zygote_path, Alias, Mon, any},
            Path =
                receive
                    {Mon, {ok, P}} -> P;
                    {Mon, _} -> none;
                    {'DOWN', Mon, process, Holder, _} -> none
                after ?STARTUP_TIMEOUT -> none
                end,
            unalias(Alias),
            demonitor(Mon, [flush]),
            case Path of
                none -> missing;
                _ -> forked_adopt(Path, S, Cleanup, Remember)
            end
    end.

forked_adopt(Path, Spec, Cleanup, Remember) ->
    Watch = make_ref(),
    case spare_ready(spare_connect(Path), Watch, self()) of
        {ok, Chan, Ready} ->
            case Remember(Ready) of
                ok ->
                    chan_send(Chan, adoption(Spec)),
                    case adoption_result(Chan, Watch, Ready, maps:get(run_dir, Spec), Cleanup) of
                        {ok, nil} -> ready;
                        {error, lost} -> missing;
                        _ -> unconfirmed
                    end;
                _ ->
                    spare_cleanup(Chan, Ready, Cleanup),
                    unconfirmed
            end;
        stale ->
            missing;
        Failed ->
            log({zygote_fork_failed, Failed}),
            missing
    end.

%% The zygote: one interpreter per daemon that imported what a spare imports
%% and forks a child per spare (albedo_zygote.py). Linux only unless
%% ALBEDO_KERNEL_ZYGOTE=1; 0 turns it off. It serves the first runtime owner
%% that asks, stops with that owner, and exits on its own once the bundle
%% changes, so the next spare starts a fresh one. None means "use a port".
zygote_path(Owner) ->
    Enabled =
        case os:getenv("ALBEDO_KERNEL_ZYGOTE") of
            "0" -> false;
            "1" -> true;
            _ -> os:type() =:= {unix, linux}
        end,
    case Enabled of
        false ->
            none;
        true ->
            Holder =
                case whereis(albedo_zygote) of
                    undefined -> zygote_holder(Owner);
                    Pid -> Pid
                end,
            Alias = alias(),
            Mon = monitor(process, Holder),
            Holder ! {zygote_path, Alias, Mon, Owner},
            Result =
                receive
                    {Mon, Reply} -> Reply;
                    {'DOWN', Mon, process, Holder, _} -> none
                after ?STARTUP_TIMEOUT -> none
                end,
            unalias(Alias),
            demonitor(Mon, [flush]),
            Result
    end.

%% The holder is registered before it starts, so spares warming together
%% share one zygote rather than one of them starting a spare directly.
zygote_holder(Owner) ->
    Pid = spawn(fun() ->
        receive
            start -> zygote_start(Owner)
        end
    end),
    try register(albedo_zygote, Pid) of
        true ->
            Pid ! start,
            Pid
    catch
        error:badarg ->
            exit(Pid, kill),
            case whereis(albedo_zygote) of
                undefined -> zygote_holder(Owner);
                Holder -> Holder
            end
    end.

zygote_start(Owner) ->
    albedo_process:label(<<"albedo_zygote">>, <<>>),
    Watch = monitor(process, Owner),
    Dir = filename:join(
        os:getenv("TMPDIR", "/tmp"),
        "albedo-z-" ++ os:getpid() ++ "-" ++ integer_to_list(erlang:unique_integer([positive]))
    ),
    Path = filename:join(Dir, "s"),
    case {file:make_dir(Dir), 'albedo@harness@kernel@python_tree':paths()} of
        {ok, {ok, {Python, Bridge}}} ->
            ok = file:change_mode(Dir, 8#700),
            Script = filename:join(filename:dirname(Bridge), <<"albedo_zygote.py">>),
            Executable = albedo_process_name:python(Python, "zygote"),
            Port = open_port(
                {spawn_executable, binary_to_list(Executable)},
                [
                    binary,
                    {line, 1048576},
                    use_stdio,
                    eof,
                    hide,
                    {args, ["-u", binary_to_list(Script), Path]},
                    {env, 'albedo@harness@kernel@environment':clean()}
                ]
            ),
            Ready =
                receive
                    {Port, {data, {eol, _}}} -> ok;
                    {Port, eof} -> closed
                after ?STARTUP_TIMEOUT -> timeout
                end,
            case Ready of
                ok -> zygote_loop(Owner, Watch, Port, list_to_binary(Path));
                closed -> log({zygote_failed, <<"exited before it was ready">>});
                timeout -> log({zygote_failed, <<"imports timed out">>})
            end,
            catch port_close(Port);
        {{error, Reason}, _} ->
            log({zygote_failed, {make_dir, Dir, Reason}});
        {_, {error, Reason}} ->
            log({zygote_failed, Reason})
    end,
    file:del_dir_r(Dir).

%% It exits once a minute passes with no fork asked of it; the next spare
%% starts another.
zygote_loop(Owner, Watch, Port, Path) ->
    receive
        {zygote_path, From, Ref, Asker} ->
            From !
                {Ref,
                    case Asker of
                        Owner -> {ok, Path};
                        any -> {ok, Path};
                        _ -> none
                    end},
            zygote_loop(Owner, Watch, Port, Path);
        {'DOWN', Watch, process, Owner, _} ->
            ok;
        {Port, eof} ->
            ok;
        {Port, {data, _}} ->
            zygote_loop(Owner, Watch, Port, Path)
    after albedo_clock:delay(?ZYGOTE_IDLE_MS) -> ok
    end.

log(Event) ->
    _ =
        try
            logger:error("albedo_python: ~0p", [Event], #{gl => whereis(user)})
        catch
            _:_ -> ok
        end,
    ok.

detail(Reason) -> unicode:characters_to_binary(io_lib:format("~p", [Reason])).
