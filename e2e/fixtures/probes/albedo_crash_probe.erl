%% Stop the daemon dead at a named point, so a test can check what a crash
%% there keeps.
-module(albedo_crash_probe).
-export([arm/4, missing/1]).

%% Halts the VM, without flushing or closing anything, the Nth time
%% Module:Function is called (When = call) or returns {ok, _} (When =
%% return): what a kill -9 at that point leaves. Trace messages arrive
%% asynchronously, so a call point halts as the call starts, not before
%% its first instruction.
arm(Module, Function, Nth, When) ->
    Tracer = spawn(fun() -> wait(Module, Function, Nth, When) end),
    erlang:trace(all, true, [call, {tracer, Tracer}]),
    Actions =
        case When of
            return -> [{return_trace}];
            call -> []
        end,
    erlang:trace_pattern({Module, Function, '_'}, [{'_', [], Actions}], [local]),
    <<"armed">>.

%% The {Module, Function} points that name no function, as text: a renamed
%% point would never fire, and its cases would only crash at rest.
missing(Points) ->
    Gone = [
        io_lib:format("~p:~p ", [Module, Function])
     || {Module, Function} <- Points,
        not lists:keymember(Function, 1, Module:module_info(functions))
    ],
    iolist_to_binary(Gone).

wait(Module, Function, Nth, When) ->
    receive
        Message ->
            case hit(Message, Module, Function, When) of
                true when Nth =< 1 -> erlang:halt(137, [{flush, false}]);
                true -> wait(Module, Function, Nth - 1, When);
                false -> wait(Module, Function, Nth, When)
            end
    end.

hit({trace, _, call, {Module, Function, _}}, Module, Function, call) ->
    true;
hit({trace, _, return_from, {Module, Function, _}, {ok, _}}, Module, Function, return) ->
    true;
hit(_, _, _, _) ->
    false.
