-module(albedo_settings_lock).
%% The held mark of the settings lock. albedo/harness/sdk/settings_store.gleam
%% owns the lock: its key, wait, recovery and nesting. This stays Erlang for
%% try/after, which Gleam lacks. A run that crashes inside a process that
%% survives, because a caller caught the crash, must still clear its mark, or
%% later calls in that process would skip the lock.
-export([holding/2]).

holding(Key, Run) ->
    put(Key, held),
    try
        Run()
    after
        erase(Key)
    end.
