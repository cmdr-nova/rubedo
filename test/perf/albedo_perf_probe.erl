%% Loaded only by the external performance harness through the inspect node.
-module(albedo_perf_probe).
-export([start/0, snapshot/0, peak/0, stop/0, kernels/0]).

start() ->
    Pid = spawn(fun() -> sampler(0) end),
    true = register(albedo_perf_sampler, Pid),
    json:encode(#{started => true}).

sampler(Peak) ->
    receive
        {peak, From, Ref} -> From ! {Ref, Peak}, sampler(0);
        stop -> ok
    after 50 -> sampler(max(Peak, erlang:memory(total)))
    end.

peak() ->
    Ref = make_ref(), albedo_perf_sampler ! {peak, self(), Ref},
    receive {Ref, Value} -> json:encode(#{total => Value})
    after 5000 -> error(sampler_timeout) end.

stop() -> albedo_perf_sampler ! stop, json:encode(#{stopped => true}).

snapshot() ->
    lists:foreach(fun(P) -> try erlang:garbage_collect(P) catch error:badarg -> ok end end, processes()),
    Sessions = [{Id, P} || P <- processes(),
        {albedo_session, Id} <- [proc_lib:get_label(P)]],
    Owned = maps:from_list([{Id, owned(P)} || {Id, P} <- Sessions]),
    json:encode(#{beam => maps:from_list(erlang:memory()), sessions => Owned, kernels => held()}).

%% Held session kernels by session id, without a GC.
kernels() -> json:encode(held()).

held() ->
    [Name] = [N || N <- registered(), lists:prefix("albedo_registry", atom_to_list(N))],
    {ok, Runtime} = 'albedo@daemon@registry':host('gleam@erlang@process':named_subject(Name)),
    maps:from_list([{Id, Pid} || {Id, Kernel} <- 'albedo@harness@runtime':held_kernels(Runtime),
        {ok, Pid} <- ['albedo@harness@runtime':kernel_pid(Kernel)]]).

owned(Owner) ->
    Pids = [P || P <- processes(), owns(Owner, P)],
    #{processes => length(Pids), bytes => lists:sum([memory(P) || P <- Pids])}.

owns(Owner, Owner) -> true;
owns(Owner, P) ->
    case process_info(P, dictionary) of
        {dictionary, Dict} -> lists:member(Owner, proplists:get_value('$ancestors', Dict, []));
        undefined -> false
    end.

memory(P) ->
    case process_info(P, memory) of
        {memory, Bytes} -> Bytes;
        undefined -> 0
    end.
