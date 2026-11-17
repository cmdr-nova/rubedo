%% Stop the daemon dead right after a named commit returns, so a test can
%% check what a crash at that exact point keeps.
-module(albedo_crash_probe).
-export([arm/3]).

%% Halts the VM, without flushing or closing anything, the Nth time
%% Module:Function returns {ok, _}: what a kill -9 at that point leaves.
arm(Module, Function, Nth) ->
    Tracer = spawn(fun() -> wait(Module, Function, Nth) end),
    erlang:trace(all, true, [call, {tracer, Tracer}]),
    erlang:trace_pattern({Module, Function, '_'}, [{'_', [], [{return_trace}]}], [local]),
    <<"armed">>.

wait(Module, Function, Nth) ->
    receive
        {trace, _, return_from, {Module, Function, _}, {ok, _}} when Nth =< 1 ->
            erlang:halt(137, [{flush, false}]);
        {trace, _, return_from, {Module, Function, _}, {ok, _}} ->
            wait(Module, Function, Nth - 1);
        _ ->
            wait(Module, Function, Nth)
    end.
