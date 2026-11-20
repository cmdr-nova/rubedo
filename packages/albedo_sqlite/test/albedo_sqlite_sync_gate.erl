%% Loads albedo_sqlite_sync_gate.c, which wraps the default SQLite VFS so a
%% marker file can hold xSync (see the C file). Install before the first
%% connection that should be gated opens.
-module(albedo_sqlite_sync_gate).
-export([install/2, installed/0]).

install(Library, Gate) ->
    {module, esqlite3_nif} = code:ensure_loaded(esqlite3_nif),
    Sqlite = filename:join(code:priv_dir(esqlite), "esqlite3_nif.so"),
    case
        erlang:load_nif(Library, {
            unicode:characters_to_binary(Sqlite), unicode:characters_to_binary(Gate)
        })
    of
        ok -> nil;
        {error, {reload, _}} -> nil;
        {error, Reason} -> erlang:error({sync_gate, Reason})
    end.

installed() -> erlang:nif_error(not_loaded).
