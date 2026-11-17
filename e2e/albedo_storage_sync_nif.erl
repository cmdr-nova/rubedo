%% Install before the daemon opens its first store connection.
-module(albedo_storage_sync_nif).
-export([install/2, installed/0]).

install(Library, Gate) ->
    {module, esqlite3_nif} = code:ensure_loaded(esqlite3_nif),
    Sqlite = filename:join(code:priv_dir(esqlite), "esqlite3_nif.so"),
    erlang:load_nif(Library, {
        unicode:characters_to_binary(Sqlite), unicode:characters_to_binary(Gate)
    }).

installed() -> erlang:nif_error(not_loaded).
