%% Thin bindings for `runtime/admission.gleam`, which owns the admission policy,
%% the row transitions, and the owner process. What stays here is what Gleam
%% cannot express: catching an exception and inspecting a term's heap.
-module(albedo_runtime_admission).
-export([alive/1, lookup/2, swap/3, delete/2, increment/2, finally/2, retained_bytes/1]).

%% The pool's ETS table dies with its owner process. A caller racing that
%% teardown sees `badarg` from ETS, which this answers as `{error, nil}`.
alive(Run) ->
    try
        {ok, Run()}
    catch
        error:badarg -> {error, nil}
    end.

%% `alive` specialised, without a closure, for the operations on every
%% request's path.
lookup(Table, Key) ->
    try
        ets:lookup(Table, Key)
    catch
        error:badarg -> []
    end.

%% Replaces exactly `Old` with `New`. False when another writer changed the
%% row first or the table is gone.
swap(Table, Old, New) ->
    try
        ets:select_replace(Table, [{Old, [], [{const, New}]}]) =:= 1
    catch
        error:badarg -> false
    end.

%% Deletes exactly `Row`. False when another writer changed it first.
delete(Table, Row) ->
    try
        ets:select_delete(Table, [{Row, [], [true]}]) =:= 1
    catch
        error:badarg -> false
    end.

increment(Table, Key) ->
    try
        ets:update_counter(Table, Key, {3, 1}),
        nil
    catch
        error:badarg -> nil
    end.

%% Runs `After` whether `Run` returns or raises, and re-raises the original
%% exception unchanged.
finally(Run, After) ->
    try
        Run()
    after
        After()
    end.

%% Include off-heap backing binaries, including a large parent's tiny slice.
%% Repeated references may be counted twice. This is a conservative budget.
%% A closure's captured environment is only reachable through `fun_info`.
retained_bytes(Term) ->
    erts_debug:flat_size(Term) * erlang:system_info(wordsize) + binaries(Term).

binaries(Term) when is_binary(Term) -> binary:referenced_byte_size(Term);
binaries(Term) when is_list(Term) -> binaries_list(Term);
binaries(Term) when is_tuple(Term) -> binaries_list(tuple_to_list(Term));
binaries(Term) when is_map(Term) -> binaries_list(maps:to_list(Term));
binaries(Term) when is_function(Term) ->
    {env, Env} = erlang:fun_info(Term, env),
    binaries_list(Env);
binaries(_) ->
    0.

binaries_list([]) -> 0;
binaries_list([Head | Tail]) -> binaries(Head) + binaries(Tail);
binaries_list(Other) -> binaries(Other).
