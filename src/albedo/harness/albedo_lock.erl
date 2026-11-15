%% The try/after harness/lock.gleam needs around a held lock, which Gleam
%% lacks. lock.gleam owns the lock owner, its queue and the grant protocol.
-module(albedo_lock).
-export([run_then/2]).

%% Run(), then After() however Run ends, its exception kept.
run_then(Run, After) ->
    try
        Run()
    after
        After()
    end.
