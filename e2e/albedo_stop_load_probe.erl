%% Release and reopen many sessions at once through the live runtime.
-module(albedo_stop_load_probe).
-export([mass_json/2]).

host() ->
    [Name] = [N || N <- registered(), lists:prefix("albedo_registry", atom_to_list(N))],
    {ok, Runtime} = 'albedo@daemon@registry':host('gleam@erlang@process':named_subject(Name)),
    Runtime.

%% Every session resets (a kernel stop) and opens again at the same moment.
mass_json(Ids, Cwd) ->
    Runtime = host(),
    Parent = self(),
    [
        spawn(fun() ->
            'albedo@harness@runtime':reset_session(Runtime, Id),
            Parent ! {opened, Id, 'albedo@harness@runtime':open_session(Runtime, Id, Cwd)}
        end)
     || Id <- Ids
    ],
    Results = [
        receive
            {opened, Id, R} -> {Id, R}
        after 120000 -> {Id, timeout}
        end
     || Id <- Ids
    ],
    Failed = [Id || {Id, R} <- Results, element(1, R) =/= ok],
    json:encode(#{sessions => length(Ids), failed => length(Failed)}).
