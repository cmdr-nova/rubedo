%% Count how often the runtime walks sessions' source files, and how many
%% link lookups those walks make, between trace_start and trace_stop.
-module(albedo_observe_probe).
-export([trace_start/0, trace_stop/0]).

count(Walks, Links) ->
    receive
        {trace, _, call, {'albedo@harness@runtime@catalog', walk_sources, _}} ->
            count(Walks + 1, Links);
        {trace, _, call, {file, read_link_info, _}} ->
            count(Walks, Links + 1);
        {report, From} ->
            From ! {counted, Walks, Links}
    end.

trace_start() ->
    Tracer = spawn(fun() -> count(0, 0) end),
    register(albedo_observe_tracer, Tracer),
    {module, Catalog} = code:ensure_loaded('albedo@harness@runtime@catalog'),
    1 = erlang:trace_pattern({Catalog, walk_sources, 4}, true, [local]),
    %% Lookups with and without options both count.
    2 = erlang:trace_pattern({file, read_link_info, '_'}, true, [local]),
    erlang:trace(all, true, [call, {tracer, Tracer}]),
    json:encode(#{started => true}).

trace_stop() ->
    erlang:trace(all, false, [call]),
    albedo_observe_tracer ! {report, self()},
    {Walks, Links} =
        receive
            {counted, W, L} -> {W, L}
        after 5000 -> error(no_report)
        end,
    json:encode(#{walks => Walks, link_lookups => Links}).
