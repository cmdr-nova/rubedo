%% Role aliases change the OS process name without changing Python's arguments.
-module(albedo_process_name).
-export([python/2]).

%% Returns a named executable, or the original path when naming is unavailable.
python(Python0, Role) ->
    Python = unicode:characters_to_binary(Python0),
    Home = albedo_extension_settings:home(),
    Name = case {Role, os:type()} of
        {"spare", {unix, darwin}} -> "albedo-kernel";
        _ -> "albedo-" ++ Role
    end,
    Path = unicode:characters_to_binary(filename:absname(filename:join([Home, "bin", Name]))),
    case file:read_link(Path) of
        {ok, Python} -> Path;
        _ -> refresh(Python, Path)
    end.

refresh(Python, Path) ->
    Temp = <<Path/binary, ".", (list_to_binary(os:getpid()))/binary, ".",
             (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
    try
        ok = filelib:ensure_dir(Path),
        ok = file:make_symlink(Python, Temp),
        ok = file:rename(Temp, Path),
        Path
    catch _:_ -> Python
    after file:delete(Temp)
    end.
