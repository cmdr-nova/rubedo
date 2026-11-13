-module(albedo_claude_files).
%% Caller-local quarantine and native rejection-generation references.
%% Upload, cache, and rejection policy is Gleam.
-export([quarantined/2, quarantine/2, generation/2, invalidate/2]).

quarantined(Home, Account) -> get({?MODULE, Home, Account}) =:= true.

quarantine(Home, Account) ->
    put({?MODULE, Home, Account}, true),
    nil.

%% Called under the cache file mutex. Fresh references fence old upload tickets
%% even if the registry owner restarts. These generations never go to disk.
generation(Home, Account) ->
    Key = {Home, Account},
    case albedo_registry:lookup(albedo_claude_file_generations, Key) of
        {ok, Generation} -> Generation;
        undefined -> invalidate(Home, Account)
    end.

invalidate(Home, Account) ->
    Generation = make_ref(),
    albedo_registry:register(albedo_claude_file_generations, {Home, Account}, Generation),
    Generation.
