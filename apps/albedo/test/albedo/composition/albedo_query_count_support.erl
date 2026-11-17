%% Counts the SQL statements a store runs while a callback runs, by tracing
%% calls of sqlight:query/4 in the store's own process. An in-memory store
%% runs every query, read or write, in that process.
-module(albedo_query_count_support).
-export([count/2]).

count(Pid, Run) ->
    MFA = {sqlight, query, 4},
    erlang:trace_pattern(MFA, true, [local]),
    erlang:trace(Pid, true, [call, {tracer, self()}]),
    Result = Run(),
    erlang:trace(Pid, false, [call]),
    erlang:trace_pattern(MFA, false, [local]),
    Ref = erlang:trace_delivered(Pid),
    receive
        {trace_delivered, Pid, Ref} -> ok
    end,
    {drain(0), Result}.

drain(Count) ->
    receive
        {trace, _, call, {sqlight, query, _}} -> drain(Count + 1)
    after 0 -> Count
    end.
