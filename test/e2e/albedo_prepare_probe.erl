%% Exercise runtime.prepare_session_async against the live daemon runtime.
-module(albedo_prepare_probe).
-export([prepare_json/2]).

host() ->
    [Name] = [N || N <- registered(), lists:prefix("albedo_registry", atom_to_list(N))],
    {ok, Runtime} = 'albedo@daemon@registry':host('gleam@erlang@process':named_subject(Name)),
    Runtime.

prepare_json(Id, Cwd) ->
    Runtime = host(),
    Parent = self(),
    'albedo@harness@runtime':prepare_session_async(
        Runtime,
        Id,
        Cwd,
        fun(Value) -> Parent ! {prepared, Value} end
    ),
    {ok, Prepared} =
        receive
            {prepared, {ok, P}} -> {ok, P}
        after 15000 -> error(prepare_timeout)
        end,
    Tools = 'albedo@harness@runtime':tools(Prepared),
    Held = lists:keymember(Id, 1, 'albedo@harness@runtime':held_kernels(Runtime)),
    json:encode(#{
        tools => length(Tools),
        kernel_held => Held,
        instructions => byte_size('albedo@harness@runtime':instructions(Prepared)) > 0
    }).
