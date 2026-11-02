%% Exercise fresh-spare adoption through the real kernel/link stack.
-module(albedo_kernel_spare_probe).
-export([run_json/3, stop_json/0, replace_json/1]).

run_json(Id, Cwd, ChangedBundle) ->
    [Name] = [N || N <- registered(), lists:prefix("albedo_registry", atom_to_list(N))],
    {ok, Runtime} = 'albedo@daemon@registry':host('gleam@erlang@process':named_subject(Name)),
    Ledger = 'albedo@harness@runtime':ledger(Runtime),
    Owner = 'albedo@daemon@store':owner(Ledger),
    Host = fun(_, _) -> <<"{\"ok\":true,\"value\":null}">> end,
    {ok, Spare} = albedo_python:start_spare(Owner),
    true = albedo_python:spare_current(Spare),
    case ChangedBundle of
        <<>> -> ok;
        PathToChange -> ok = file:write_file(PathToChange, <<"\n# changed after spare import\n">>, [append])
    end,
    Start = erlang:monotonic_time(microsecond),
    {ok, {Kernel, _}} = 'albedo@harness@extensions@python@kernel':open_with_spare(
        Ledger, Id, Cwd, Host, [<<"run">>], {some, Spare}),
    AdoptUs = erlang:monotonic_time(microsecond) - Start,
    false = albedo_python:spare_current(Spare),
    {ok, nil} = albedo_python:stop_spare(Spare),
    try
        Defined = execute(Kernel, <<"define">>, <<"import fractions\nanswer=7\nrows=[1,2,3]\ndef helper(x):\n    return fractions.Fraction(x,answer)\nprint('defined')">>),
        Path = <<Cwd/binary, "/namespace.state">>,
        {ok, _} = 'albedo@harness@extensions@python@kernel':snapshot(Kernel, Path, 5000),
        {ok, nil} = albedo_python:stop(Kernel),
        {ok, Spare2} = albedo_python:start_spare(Owner),
        {ok, {Restored, _}} = 'albedo@harness@extensions@python@kernel':open_with_spare(
            Ledger, Id, Cwd, Host, [<<"run">>], {some, Spare2}),
        try
            {ok, _} = 'albedo@harness@extensions@python@kernel':restore(Restored, Path, 5000),
            Recalled = execute(Restored, <<"recall">>, <<"assert helper(21)==3 and rows==[1,2,3]\nprint('SPARE_OK')">>),
            WaitIdle = fun Again(0) -> error(kernel_not_quiet);
                           Again(N) -> case albedo_python:live_work(Restored) of
                               {ok, Count} -> Count;
                               _ -> receive after 10 -> Again(N - 1) end
                           end
                       end,
            Idle = WaitIdle(500),
            json:encode(#{defined => Defined, recalled => Recalled, live_work => Idle, adopt_us => AdoptUs})
        after albedo_python:stop(Restored) end
    after albedo_python:stop(Kernel) end.

replace_json(Id) ->
    [Name] = [N || N <- registered(), lists:prefix("albedo_registry", atom_to_list(N))],
    {ok, Runtime} = 'albedo@daemon@registry':host('gleam@erlang@process':named_subject(Name)),
    Ledger = 'albedo@harness@runtime':ledger(Runtime),
    {some, Record} = 'albedo@harness@extensions@python@link':find(Ledger, Id),
    Replacement = setelement(3, Record, <<"replacement">>),
    {ok, nil} = 'albedo@harness@extensions@python@link':create(Ledger, Replacement),
    json:encode(#{replaced => true}).

stop_json() ->
    Owner = spawn(fun() -> receive stop -> ok end end),
    {ok, Spare} = albedo_python:start_spare(Owner),
    {ok, nil} = albedo_python:stop_spare(Spare),
    false = albedo_python:spare_current(Spare),
    {ok, Spare2} = albedo_python:start_spare(Owner),
    Owner ! stop,
    Wait = fun Again(0) -> error(spare_outlived_owner);
               Again(N) -> case albedo_python:spare_current(Spare2) of
                   false -> ok;
                   true -> receive after 10 -> Again(N - 1) end
               end
           end,
    Wait(500),
    json:encode(#{stopped => true}).

execute(Kernel, Id, Code) ->
    Data = iolist_to_binary(json:encode(#{type => <<"execute">>, id => Id, code => Code})),
    {ok, Reply} = albedo_python:execute(Kernel, Id, Data, 5000, none),
    json:decode(Reply).
