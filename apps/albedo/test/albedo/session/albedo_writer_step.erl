%% Step a store's writer one queue at a time until a chosen run waits behind
%% a held gate, so a test can act inside the window that run's commit opens.
%% The gate is a run that blocks the writer; the coordinator lets the writer
%% through one batch at a time and reads the queued runs' callback names.
%%
%% Each gate is the coordinator pid `start` returns. Test modules run in
%% parallel, so a gate must not be found by a registered name: two held at
%% once would collide.
-module(albedo_writer_step).
-export([start/1, hold_before/2, queued/2, release/1]).

%% Hold `Store`'s writer now; nothing queued after this runs until a release.
%% Returns once the gate holds the writer, or fails with the reason the
%% coordinator stopped. How long holding takes depends on what the writer is
%% running, which the test's own deadline bounds.
start(Store) ->
    Caller = self(),
    {Pid, Monitor} = spawn_monitor(fun() -> init(Caller, Store) end),
    receive
        {started, Pid} ->
            demonitor(Monitor, [flush]),
            Pid;
        {'DOWN', Monitor, process, Pid, Reason} ->
            error({gate_failed, Reason})
    end.

%% Let the writer through, one batch at a time, until a run whose callback
%% names Pattern is queued behind the gate.
hold_before(Gate, Pattern) -> ask(Gate, {hold_before, Pattern}).

%% Wait until a run whose callback names Pattern is queued behind the gate.
queued(Gate, Pattern) -> ask(Gate, {queued, Pattern}).

release(Gate) -> ask(Gate, release).

ask(Pid, Request) ->
    Monitor = monitor(process, Pid),
    Pid ! {Request, self(), Monitor},
    receive
        {Monitor, Answer} ->
            demonitor(Monitor, [flush]),
            Answer;
        {'DOWN', Monitor, process, Pid, Reason} ->
            error({step_failed, Reason})
    after 30000 -> error(step_timeout)
    end.

init(Caller, Store) ->
    Writer = {element(2, Store), 'albedo_sdk@store':owner(Store)},
    Gate = enter(gate(Writer)),
    Caller ! {started, self()},
    serve(Writer, Gate).

serve(Writer, Gate) ->
    receive
        {{hold_before, Pattern}, From, Ref} ->
            Held = step(Writer, Gate, Pattern, deadline()),
            From ! {Ref, <<"held">>},
            serve(Writer, Held);
        {{queued, Pattern}, From, Ref} ->
            wait_for(Writer, names(Pattern), deadline()),
            From ! {Ref, <<"queued">>},
            serve(Writer, Gate);
        {release, From, Ref} ->
            open(Writer, Gate),
            From ! {Ref, <<"released">>}
    after 60000 -> open(Writer, Gate)
    end.

step(Writer, Gate, Pattern, Deadline) ->
    Names = wait_for(Writer, fun(_) -> true end, Deadline),
    case lists:any(names(Pattern), Names) of
        true ->
            Gate;
        false ->
            %% An alone run ends the writer's batch: what is queued now
            %% commits and is delivered before the next gate holds it again.
            Next = gate(Writer),
            open(Writer, Gate),
            step(Writer, enter(Next), Pattern, Deadline)
    end.

names(Pattern) -> fun(Name) -> binary:match(Name, Pattern) =/= nomatch end.

%% Names of the queued runs once one of them is Wanted.
wait_for({_, Pid} = Writer, Wanted, Deadline) ->
    {messages, Messages} = process_info(Pid, messages),
    Names = [
        Name
     || {_, Run} <- Messages,
        is_tuple(Run),
        tuple_size(Run) =:= 5,
        element(1, Run) =:= run,
        Name <- [element(3, Run) | inner(element(5, Run), 4)]
    ],
    case lists:any(Wanted, Names) of
        true ->
            Names;
        false ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> receive
                    after 5 -> wait_for(Writer, Wanted, Deadline)
                    end;
                false -> error({never_queued, Names})
            end
    end.

%% The names of the closures a queued run captured: a write the session queues
%% through a shared helper is named only by the closure it wraps.
inner(_, 0) ->
    [];
inner(Fun, Depth) ->
    {env, Env} = erlang:fun_info(Fun, env),
    lists:append([
        [albedo_process:callback_name(F) | inner(F, Depth - 1)]
     || F <- Env, is_function(F)
    ]).

%% Queues a gate that runs alone on the writer and blocks it until opened.
gate({Subject, _}) ->
    Coordinator = self(),
    Ref = make_ref(),
    Block = fun(_Db) ->
        Coordinator ! {entered, Ref},
        receive
            {open, Ref} -> ok
        after 60000 -> ok
        end,
        fun() -> nil end
    end,
    'gleam@erlang@process':send(Subject, {run, self(), <<"writer step gate">>, true, Block}),
    Ref.

enter(Ref) ->
    receive
        {entered, Ref} -> Ref
    after 20000 -> error(gate_never_entered)
    end.

open({_, Pid}, Ref) -> Pid ! {open, Ref}.

deadline() -> erlang:monotonic_time(millisecond) + 20000.
