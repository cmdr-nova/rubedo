%% Shared ETS plumbing for keyed registries whose table must outlive every
%% individual caller. The daemon, the harness, the SDK and extension natives
%% all use it, so it lives outside each of them. Each table's payload contract
%% belongs to its own module: albedo_mailbox carries the call that tells a
%% session its inbox changed, albedo_commands carries session state operations,
%% sdk/model_lists' albedo_model_lists table carries cached model lists and
%% sdk/once's albedo_sdk_once table carries the process that holds a
%% single-flight claim.
-module(albedo_registry).
-export([register/3, forget/2, lookup/2, call/6, claim/3, release/3]).

register(Table, Id, Fun) ->
    ensure_table(Table),
    true = ets:insert(Table, {Id, Fun}),
    nil.

forget(Table, Id) ->
    try
        ets:delete(Table, Id)
    catch
        error:badarg -> ok
    end,
    nil.

%% Stores Value under Id only when Id is absent, atomically against every other
%% claim, and reports whether it did.
claim(Table, Id, Value) ->
    ensure_table(Table),
    ets:insert_new(Table, {Id, Value}).

%% Removes Id only while it still holds Value, so a holder cannot release a
%% claim that a later holder has taken since.
release(Table, Id, Value) ->
    try
        ets:delete_object(Table, {Id, Value})
    catch
        error:badarg -> ok
    end,
    nil.

%% The stored value, or undefined when the table or the entry is gone.
lookup(Table, Id) ->
    try ets:lookup(Table, Id) of
        [{_, Value}] -> {ok, Value};
        _ -> undefined
    catch
        error:badarg -> undefined
    end.

%% Runs a registered closure and answers Missing when it is not registered and
%% Crashed when it dies mid-call: the caller runs outside the session actor,
%% so a dead closure must still produce an answer, not an exception.
call(Table, Id, Arity, Args, Missing, Crashed) ->
    case lookup(Table, Id) of
        {ok, Fun} when is_function(Fun, Arity) ->
            try
                apply(Fun, Args)
            catch
                _:_ -> Crashed
            end;
        _ ->
            Missing
    end.

ensure_table(Table) ->
    case ets:whereis(Table) of
        undefined ->
            Parent = self(),
            Ready = make_ref(),
            {Owner, Monitor} = spawn_monitor(fun() -> table_owner(Table, Parent, Ready) end),
            receive
                {Ready, ready} ->
                    demonitor(Monitor, [flush]),
                    ok;
                {'DOWN', Monitor, process, Owner, Reason} ->
                    error({table_start_failed, Table, Reason})
            end;
        _ ->
            ok
    end.

%% The winning owner outlives registering callers. Losing creators acknowledge
%% the existing table and exit instead of leaving an idle process behind.
table_owner(Table, Parent, Ready) ->
    Created =
        try ets:new(Table, [public, named_table, {read_concurrency, true}]) of
            _ -> true
        catch
            error:badarg ->
                case ets:whereis(Table) of
                    undefined -> error({table_creation_failed, Table});
                    _ -> false
                end
        end,
    Parent ! {Ready, ready},
    case Created of
        true ->
            receive
                stop -> ok
            end;
        false ->
            ok
    end.
