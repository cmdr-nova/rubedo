%% The exception handling albedo_protect.gleam needs, which Gleam lacks: a
%% catch that answers a crash as a value, and a try/after that keeps the
%% original exception. albedo_protect.gleam owns what each caller does with a
%% crash.
-module(albedo_protect_ffi).
-export([run/1, rescue/1, finally/2]).

%% Run's value, or how it crashed as text.
run(Fun) ->
    try
        {ok, Fun()}
    catch
        Class:Reason -> {error, iolist_to_binary(io_lib:format("~p: ~P", [Class, Reason, 12]))}
    end.

%% Run's value, or {crash, Class, Reason, Stack}: albedo_protect.Crash.
rescue(Run) ->
    try
        {ok, Run()}
    catch
        Class:Reason:Stack -> {error, {crash, Class, Reason, Stack}}
    end.

%% Run(), then After() however Run ends, its exception kept.
finally(Run, After) ->
    try
        Run()
    after
        After()
    end.
