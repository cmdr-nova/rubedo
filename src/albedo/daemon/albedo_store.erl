%% The writer connection a store's owner process keeps for reentrant runs,
%% and the callbacks a run asks for once its write commits.
-module(albedo_store).
-export([hold/1, held/0, after_commit/1, take_committed/0, committed_mark/0, committed_restore/1]).

hold(Db) ->
    put(albedo_store_connection, Db),
    nil.

held() ->
    case get(albedo_store_connection) of
        undefined -> {error, nil};
        Db -> {ok, Db}
    end.

after_commit(Callback) ->
    case get(albedo_store_committed) of
        undefined -> put(albedo_store_committed, [Callback]);
        Callbacks -> put(albedo_store_committed, [Callback | Callbacks])
    end,
    nil.

%% The callbacks registered since the last take, oldest first.
take_committed() ->
    case erase(albedo_store_committed) of
        undefined -> [];
        Callbacks -> lists:reverse(Callbacks)
    end.

%% What is registered now, for a transaction to restore if it rolls back.
committed_mark() ->
    get(albedo_store_committed).

committed_restore(undefined) ->
    erase(albedo_store_committed),
    nil;
committed_restore(Callbacks) ->
    put(albedo_store_committed, Callbacks),
    nil.
