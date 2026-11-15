-module(albedo_settings_store).
%% The raising settings API for callers that run inside guarded/1.
%% albedo/harness/sdk/settings_store.gleam owns the store and answers each
%% failure as a value. This module stays Erlang because Gleam can neither
%% raise a chosen term nor catch one: read/2, object/2, commit_group/2 and
%% check/1 raise {settings, Reason}, and guarded/1 turns that, or any other
%% crash, back into an error. Move a caller to the Gleam results to retire it.
-export([read/2, object/2, commit_group/2, check/1, guarded/1]).

-define(STORE, 'albedo@harness@sdk@settings_store').

read(Home, File) -> value(?STORE:load(Home, File)).

object(Key, Map) -> value(?STORE:section(Map, Key)).

commit_group(Home, Documents) ->
    case ?STORE:commit(Home, Documents) of
        {ok, nil} -> ok;
        {error, {unavailable, Reason}} -> throw({settings, Reason});
        {error, refused} -> error(invalid_settings_replacement)
    end.

check({ok, _}) -> ok;
check({error, Error}) -> throw({settings, Error}).

guarded(Run) ->
    try
        Run()
    catch
        throw:{settings, Error} -> {error, Error};
        _:_ -> {error, <<"invalid settings">>}
    end.

value({ok, Value}) -> Value;
value({error, Error}) -> throw({settings, Error}).
