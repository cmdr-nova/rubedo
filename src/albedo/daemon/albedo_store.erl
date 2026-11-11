%% The writer connection a store's owner process keeps for reentrant runs.
-module(albedo_store).
-export([hold/1, held/0]).

hold(Db) ->
    put(albedo_store_connection, Db),
    nil.

held() ->
    case get(albedo_store_connection) of
        undefined -> {error, nil};
        Db -> {ok, Db}
    end.
