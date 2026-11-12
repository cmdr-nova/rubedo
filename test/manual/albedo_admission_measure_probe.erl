%% A real-daemon mixed preparation, observation and stop burst.
-module(albedo_admission_measure_probe).
-export([burst_json/2]).
host() ->
    [Name] = [N || N <- registered(), lists:prefix("albedo_registry", atom_to_list(N))],
    {ok, Host} = 'albedo@daemon@registry':host('gleam@erlang@process':named_subject(Name)),
    Host.
burst_json(Ids, Cwd) ->
    Host = host(),
    Parent = self(),
    Jobs = lists:append([
        [
            {open, fun() -> 'albedo@harness@runtime':open_session(Host, Id, Cwd) end},
            {observe, fun() ->
                'albedo@harness@runtime':observe_composition(
                    Host, 'albedo@harness@sdk@settings':home(), Id
                )
            end},
            {reset, fun() -> 'albedo@harness@runtime':reset_session(Host, Id) end}
        ]
     || Id <- Ids
    ]),
    [
        spawn(fun() ->
            Result =
                try
                    Job()
                catch
                    Class:Reason -> {'EXIT', {Class, Reason}}
                end,
            Parent ! {done, Operation, Result}
        end)
     || {Operation, Job} <- Jobs
    ],
    Results = [
        receive
            {done, Operation, Result} -> {Operation, Result}
        after 180000 -> {unknown, timeout}
        end
     || _ <- Jobs
    ],
    Outcomes = lists:foldl(
        fun({Operation, Result}, Acc) ->
            Category = category(Result),
            Counts = maps:get(Operation, Acc, #{}),
            Acc#{Operation => maps:update_with(Category, fun(N) -> N + 1 end, 1, Counts)}
        end,
        #{},
        Results
    ),
    json:encode(#{
        requests => length(Jobs),
        outcomes => Outcomes,
        failures => length([R || {_, R} <- Results, category(R) =/= success])
    }).

category({ok, _}) -> success;
category(nil) -> success;
category({error, _}) -> error;
category({'EXIT', _}) -> crash;
category(timeout) -> timeout;
category(_) -> unexpected.
