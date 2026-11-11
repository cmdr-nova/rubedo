-module(albedo_imagegen_calls).
%% Provider-neutral admission and resource lifetime for non-replayable image calls.
-export([cancel/2, valid_id/1, with_call/3, begin_call/2]).

-define(TIMEOUT, 600000).

valid_id(Id) when is_binary(Id), byte_size(Id) > 0, byte_size(Id) =< 128 ->
    re:run(Id, <<"\\A[A-Za-z0-9_-]+\\z">>, [{capture, none}]) =:= match;
valid_id(_) ->
    false.

begin_call(Session, Call) ->
    case valid_id(Call) of
        true ->
            case gate_call({begin_call, {Session, Call}}) of
                admitted -> {ok, nil};
                _ -> {error, <<"image generation admission unavailable or full">>}
            end;
        false ->
            {error, <<"invalid image generation call_id">>}
    end.

cancel(Session, Call) ->
    case gate_call({cancel, {Session, Call}}) of
        {stopping, Owner} ->
            Monitor = erlang:monitor(process, Owner),
            receive
                {'DOWN', Monitor, process, Owner, _} ->
                    gate_call({reap, {Session, Call}, Owner}),
                    nil
            after ?TIMEOUT + 15000 ->
                erlang:demonitor(Monitor, [flush]),
                exit(image_cancellation_timeout)
            end;
        missing ->
            nil;
        unavailable ->
            exit(image_cancellation_unavailable)
    end.

%% A missing begin is always refused: cancellation may already have removed it.
with_call(Session, Call, Run) ->
    case gate_call({lookup, {Session, Call}}) of
        {owner, Coordinator} ->
            Monitor = erlang:monitor(process, Coordinator),
            Ref = make_ref(),
            Coordinator ! {run, self(), Ref, Run},
            receive
                {Ref, Reply} ->
                    erlang:demonitor(Monitor, [flush]),
                    Reply;
                {'DOWN', Monitor, process, Coordinator, _} ->
                    uncertain(<<>>, <<"cancelled or expired">>)
            after ?TIMEOUT + 15000 ->
                erlang:demonitor(Monitor, [flush]),
                cancel(Session, Call),
                uncertain(<<>>, <<"deadline exceeded">>)
            end;
        _ ->
            {error, <<"image generation begin missing, cancelled, or expired; do not replay">>}
    end.

%% Parked coordinators cannot consume quota. Their slot expires in one minute.
coordinator(Gate) ->
    GateMonitor = erlang:monitor(process, Gate),
    try
        receive
            cancel ->
                ok;
            {'DOWN', GateMonitor, process, Gate, _} ->
                ok;
            {run, Caller, Ref, Run} ->
                CallerMonitor = erlang:monitor(process, Caller),
                process_flag(trap_exit, true),
                Owner = self(),
                {Worker, Monitor} = spawn_opt(
                    fun() ->
                        Reply =
                            try
                                Run()
                            catch
                                _:_ -> uncertain(<<>>, <<"request worker failed">>)
                            end,
                        Owner ! {image_generation_reply, self(), Reply}
                    end,
                    [link, monitor]
                ),
                Reply =
                    try
                        await_call(Worker, Monitor, GateMonitor, CallerMonitor)
                    after
                        %% Even a result can precede worker termination.
                        %% Keep the slot until its socket owner is gone.
                        StopMonitor = erlang:monitor(process, Worker),
                        unlink(Worker),
                        exit(Worker, kill),
                        receive
                            {'DOWN', StopMonitor, process, Worker, _} -> ok
                        end,
                        erlang:demonitor(Monitor, [flush]),
                        erlang:demonitor(CallerMonitor, [flush])
                    end,
                Caller ! {Ref, Reply}
        after 60000 -> ok
        end
    after
        erlang:demonitor(GateMonitor, [flush])
    end.

await_call(Worker, Monitor, GateMonitor, CallerMonitor) ->
    receive
        {image_generation_reply, Worker, Reply} ->
            Reply;
        cancel ->
            stop_call(Worker, Monitor, <<"cancelled; upstream may have completed">>);
        {'DOWN', GateMonitor, process, _, _} ->
            stop_call(Worker, Monitor, <<"admission owner ended">>);
        {'DOWN', CallerMonitor, process, _, _} ->
            stop_call(Worker, Monitor, <<"request caller ended">>);
        {'DOWN', Monitor, process, Worker, _} ->
            uncertain(<<>>, <<"request worker ended">>)
    after ?TIMEOUT -> uncertain(<<>>, <<"deadline exceeded">>)
    end.

stop_call(Worker, Monitor, Why) ->
    exit(Worker, kill),
    receive
        {'DOWN', Monitor, process, Worker, _} -> ok
    end,
    uncertain(<<>>, Why).

%% One bounded live-slot owner. No tombstones or global cancellation barriers.
gate_call(Operation) ->
    Gate = gate(),
    Ref = make_ref(),
    Monitor = erlang:monitor(process, Gate),
    Gate ! {call, self(), Ref, Operation},
    receive
        {Ref, Reply} ->
            erlang:demonitor(Monitor, [flush]),
            Reply;
        {'DOWN', Monitor, process, Gate, _} ->
            unavailable
    after 5000 ->
        erlang:demonitor(Monitor, [flush]),
        unavailable
    end.

gate() ->
    case global:whereis_name({?MODULE, admission}) of
        undefined ->
            Parent = self(),
            Ref = make_ref(),
            Pid = spawn(fun() ->
                case global:register_name({?MODULE, admission}, self()) of
                    yes ->
                        Parent ! {Ref, self()},
                        gate_loop(#{});
                    no ->
                        Parent ! {Ref, global:whereis_name({?MODULE, admission})}
                end
            end),
            Monitor = erlang:monitor(process, Pid),
            receive
                {Ref, Owner} when is_pid(Owner) ->
                    erlang:demonitor(Monitor, [flush]),
                    Owner;
                {'DOWN', Monitor, process, Pid, _} ->
                    gate()
            after 5000 ->
                erlang:demonitor(Monitor, [flush]),
                exit(admission_unavailable)
            end;
        Pid ->
            Pid
    end.

gate_loop(Entries) ->
    receive
        {call, From, Ref, {begin_call, Key = {Session, _}}} ->
            SessionCount = length([ok || {{S, _}, _} <- maps:to_list(Entries), S =:= Session]),
            case
                maps:is_key(Key, Entries) orelse map_size(Entries) >= 512 orelse SessionCount >= 8
            of
                true ->
                    From ! {Ref, refused},
                    gate_loop(Entries);
                false ->
                    Gate = self(),
                    {Owner, Monitor} = spawn_monitor(fun() -> coordinator(Gate) end),
                    From ! {Ref, admitted},
                    gate_loop(Entries#{Key => {Owner, Monitor, parked}})
            end;
        {call, From, Ref, {lookup, Key}} ->
            case maps:find(Key, Entries) of
                {ok, {Owner, Monitor, parked}} ->
                    From ! {Ref, {owner, Owner}},
                    gate_loop(Entries#{Key => {Owner, Monitor, active}});
                _ ->
                    From ! {Ref, missing},
                    gate_loop(Entries)
            end;
        {call, From, Ref, {cancel, Key}} ->
            case maps:find(Key, Entries) of
                {ok, {Owner, Monitor, _}} ->
                    Owner ! cancel,
                    From ! {Ref, {stopping, Owner}},
                    gate_loop(Entries#{Key => {Owner, Monitor, cancelling}});
                error ->
                    From ! {Ref, missing},
                    gate_loop(Entries)
            end;
        {call, From, Ref, {reap, Key, Owner}} ->
            %% The cancelling caller observed DOWN. Remove only that incarnation.
            Next =
                case maps:find(Key, Entries) of
                    {ok, {Owner, Monitor, _}} ->
                        case is_process_alive(Owner) of
                            false ->
                                erlang:demonitor(Monitor, [flush]),
                                maps:remove(Key, Entries);
                            true ->
                                Entries
                        end;
                    _ ->
                        Entries
                end,
            From ! {Ref, ok},
            gate_loop(Next);
        {'DOWN', Monitor, process, _, _} ->
            gate_loop(maps:filter(fun(_, {_, M, _}) -> M =/= Monitor end, Entries))
    end.

uncertain(_Request, Why) ->
    {error, <<"image generation ", Why/binary, "; outcome unknown; do not automatically retry">>}.
