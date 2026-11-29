%% Loaded only by the external performance harness through the inspect node.
-module(albedo_perf_probe).
-export([start/0, snapshot/0, peak/0, stop/0, kernels/0, load_code/0, quiet/0]).
-export([trace_start/0, trace_stop/0]).

start() ->
    Pid = spawn(fun() -> sampler(empty(), true) end),
    true = register(albedo_perf_sampler, Pid),
    json:encode(#{started => true}).

%% Stop listing the largest processes at each new peak. That listing asks every
%% process for its size, work the daemon then does on the sampler's clock, so a
%% scenario that counts the daemon's work turns it off.
quiet() ->
    albedo_perf_sampler ! quiet,
    json:encode(#{quiet => true}).

empty() -> #{total => 0, categories => #{}, at_peak => #{}, top => []}.

%% Each category's own maximum, and erlang:memory() and the largest
%% processes at the sample where the total peaked.
sampler(Peak = #{total := Total, categories := Categories}, Top) ->
    receive
        {peak, From, Ref} ->
            From ! {Ref, Peak},
            sampler(empty(), Top);
        quiet ->
            sampler(Peak, false);
        stop ->
            ok
    after 50 ->
        Memory = maps:from_list(erlang:memory()),
        Maxima = maps:merge_with(fun(_, A, B) -> max(A, B) end, Categories, Memory),
        case maps:get(total, Memory) > Total of
            true ->
                sampler(
                    Peak#{
                        total := maps:get(total, Memory),
                        categories := Maxima,
                        at_peak := Memory,
                        top :=
                            case Top of
                                true -> top(8);
                                false -> []
                            end
                    },
                    Top
                );
            false ->
                sampler(Peak#{categories := Maxima}, Top)
        end
    end.

peak() ->
    Ref = make_ref(),
    albedo_perf_sampler ! {peak, self(), Ref},
    receive
        {Ref, Value} -> json:encode(Value#{allocators => allocators()})
    after 5000 -> error(sampler_timeout)
    end.

%% Carrier and block bytes of every alloc_util allocator: current, and the
%% maximum since the previous call (which this call resets), summed over
%% instances and carrier kinds. The sum of per-instance maxima bounds the
%% simultaneous peak from above; it needs no sampling.
allocators() ->
    Stats = [
        Info
     || A <- erlang:system_info(alloc_util_allocators),
        Instances <- [erlang:system_info({allocator, A})],
        is_list(Instances),
        {instance, _, Info} <- Instances
    ],
    Carriers = [
        {C, M}
     || Info <- Stats,
        Kind <- [mbcs, sbcs, mbcs_pool],
        {K, Fields} <- Info,
        K =:= Kind,
        {carriers_size, C, M, _} <- Fields
    ],
    Blocks = [
        {C, M}
     || Info <- Stats,
        Kind <- [mbcs, sbcs],
        {K, Fields} <- Info,
        K =:= Kind,
        {blocks, Types} <- Fields,
        {_, Type} <- Types,
        {size, C, M, _} <- Type
    ],
    #{
        carriers => lists:sum([C || {C, _} <- Carriers]),
        carriers_max => lists:sum([M || {_, M} <- Carriers]),
        blocks => lists:sum([C || {C, _} <- Blocks]),
        blocks_max => lists:sum([M || {_, M} <- Blocks])
    }.

%% Load every module of the loaded applications, as a daemon that has served
%% a while has: a test daemon loads code lazily (ALBEDO_PRELOAD=0), which
%% otherwise lands in its first turn's peak.
load_code() ->
    Modules = lists:append([
        Mods
     || {App, _, _} <- application:loaded_applications(),
        {ok, Mods} <- [application:get_key(App, modules)]
    ]),
    _ = code:ensure_modules_loaded(Modules),
    json:encode(#{modules => length(Modules)}).

%% Diagnostic: every process's largest heap (young + old blocks + heap
%% fragments, in bytes) and off-heap binary size at the start of any of its
%% GCs between trace_start and trace_stop, the moments a heap is fullest.
trace_start() ->
    Tracer = spawn(fun() -> tracer(#{}) end),
    true = register(albedo_perf_tracer, Tracer),
    _ = erlang:trace(processes, true, [garbage_collection, {tracer, Tracer}]),
    json:encode(#{tracing => true}).

tracer(Seen) ->
    receive
        {trace, P, Event, Info} when Event =:= gc_minor_start; Event =:= gc_major_start ->
            Get = fun(Key) -> proplists:get_value(Key, Info, 0) end,
            Heap =
                (Get(heap_block_size) + Get(old_heap_block_size) + Get(mbuf_size)) *
                    erlang:system_info(wordsize),
            Bin = Get(bin_vheap_size) * erlang:system_info(wordsize),
            {H0, B0, N0, _} = maps:get(P, Seen, {0, 0, 0, undefined}),
            Label =
                case maps:get(P, Seen, undefined) of
                    {_, _, _, L} when L =/= undefined -> L;
                    _ -> name(P)
                end,
            tracer(Seen#{P => {max(H0, Heap), max(B0, Bin), N0 + 1, Label}});
        {trace, _, _, _} ->
            tracer(Seen);
        {stop, From, Ref} ->
            From ! {Ref, Seen}
    end.

trace_stop() ->
    _ = erlang:trace(processes, false, [garbage_collection]),
    Ref = make_ref(),
    albedo_perf_tracer ! {stop, self(), Ref},
    %% The tracer ends once it answers, which unregisters it.
    Seen =
        receive
            {Ref, S} -> S
        after 10000 -> error(tracer_timeout)
        end,
    Rows = lists:reverse(lists:sort([{H, B, N, L} || {_, {H, B, N, L}} <- maps:to_list(Seen)])),
    json:encode([
        #{heap => H, binary => B, gcs => N, name => L}
     || {H, B, N, L} <- lists:sublist(Rows, 25)
    ]).

stop() ->
    albedo_perf_sampler ! stop,
    json:encode(#{stopped => true}).

snapshot() ->
    lists:foreach(
        fun(P) ->
            try
                erlang:garbage_collect(P)
            catch
                error:badarg -> ok
            end
        end,
        processes()
    ),
    Sessions = [
        {Id, P}
     || P <- processes(),
        {albedo_session, Id} <- [proc_lib:get_label(P)]
    ],
    Owned = maps:from_list([{Id, owned(P)} || {Id, P} <- Sessions]),
    Work = work(),
    Beam = maps:from_list(erlang:memory()),
    json:encode(#{
        beam => Beam#{heap_slack => heap_slack(), owned_binary => owned_binary()},
        sessions => Owned,
        kernels => held(),
        top => top(12),
        work => Work
    }).

%% The BEAM's work since it started, in reductions, read together with the
%% monotonic clock so the two describe the same moment. `harness` is the part
%% this probe's own sampler did, which the daemon's work leaves out.
work() ->
    {Reductions, _} = erlang:statistics(exact_reductions),
    At = erlang:monotonic_time(microsecond),
    Harness =
        case whereis(albedo_perf_sampler) of
            undefined ->
                0;
            Sampler ->
                case process_info(Sampler, reductions) of
                    {reductions, R} -> R;
                    undefined -> 0
                end
        end,
    #{reductions => Reductions, at_us => At, harness => Harness}.

%% Bytes of the off-heap binaries some process references, each counted once.
%% erlang:memory(binary) also counts binaries no process holds (kept by ETS
%% or a NIF): in fan-out those grew in 130 KB steps at random sessions, while
%% process-held binaries grew 95 KB with every session.
owned_binary() ->
    Refs = lists:usort(
        lists:append(
            [
                [{Id, Size} || {Id, Size, _} <- Bins]
             || P <- processes(), {binary, Bins} <- [process_info(P, binary)]
            ]
        )
    ),
    lists:sum([Size || {_, Size} <- Refs]).

%% Bytes of process heap blocks that hold no data after the GC. A major GC
%% sizes a heap to the next step of the heap-size table above its live data,
%% so a process whose data sits near a step boundary flips between two heap
%% sizes from one checkpoint to the next: the runtime actor moved 1.0 MB
%% back and forth at sessions 17 to 20 of fan-out in every run.
heap_slack() ->
    Words = lists:sum([slack(P) || P <- processes()]),
    Words * erlang:system_info(wordsize).

slack(P) ->
    case process_info(P, garbage_collection_info) of
        {garbage_collection_info, Info} ->
            Get = fun(Key) -> proplists:get_value(Key, Info, 0) end,
            Get(heap_block_size) - Get(heap_size) - Get(stack_size) +
                Get(old_heap_block_size) - Get(old_heap_size);
        undefined ->
            0
    end.

%% The largest processes after the GC, so a step in BEAM memory names its owner.
top(N) ->
    Sized = [{memory(P), P} || P <- processes()],
    [
        #{name => name(P), memory => Bytes, binary => binary_bytes(P)}
     || {Bytes, P} <- lists:sublist(lists:reverse(lists:sort(Sized)), N)
    ].

name(P) ->
    try
        label(P)
    catch
        _:_ -> <<"exited">>
    end.

label(P) ->
    case process_info(P, registered_name) of
        {registered_name, Name} ->
            atom_to_binary(Name);
        _ ->
            case proc_lib:get_label(P) of
                undefined ->
                    {M, F, A} =
                        case proc_lib:initial_call(P) of
                            false -> element(2, process_info(P, current_function));
                            Call -> Call
                        end,
                    iolist_to_binary(io_lib:format("~s:~s/~p", [M, F, A]));
                Label ->
                    iolist_to_binary(io_lib:format("~0p", [Label]))
            end
    end.

binary_bytes(P) ->
    case process_info(P, binary) of
        {binary, Refs} -> lists:sum([Size || {_, Size, _} <- Refs]);
        undefined -> 0
    end.

%% Held session kernels by session id, without a GC.
kernels() -> json:encode(held()).

held() ->
    [Name] = [N || N <- registered(), lists:prefix("albedo_registry", atom_to_list(N))],
    {ok, Runtime} = 'albedo@session@registry':host('gleam@erlang@process':named_subject(Name)),
    maps:from_list([
        {Id, Pid}
     || {Id, Kernel} <- 'albedo@runtime':held_kernels(Runtime),
        {ok, Pid} <- ['albedo@runtime':kernel_pid(Kernel)]
    ]).

owned(Owner) ->
    Pids = [P || P <- processes(), owns(Owner, P)],
    #{processes => length(Pids), bytes => lists:sum([memory(P) || P <- Pids])}.

owns(Owner, Owner) ->
    true;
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
