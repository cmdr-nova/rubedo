%% Role aliases change the OS process name without changing Python's arguments.
-module(albedo_process_name).
-export([python/2]).

-define(FRAMEWORK_APP, "Resources/Python.app/Contents/MacOS/Python").

%% Returns a named executable, or the original path when naming is unavailable.
python(Python0, Role) ->
    Python = unicode:characters_to_binary(interpreter(Python0)),
    Home = 'albedo@harness@sdk@settings':home(),
    Name =
        case {Role, os:type()} of
            {"spare", {unix, darwin}} -> "albedo-kernel";
            _ -> "albedo-" ++ Role
        end,
    Path = unicode:characters_to_binary(filename:absname(filename:join([Home, "bin", Name]))),
    case file:read_link(Path) of
        {ok, Python} -> Path;
        _ -> refresh(Python, Path)
    end.

%% A macOS framework's bin/python is a stub that re-execs Python.app's
%% executable, which then shows as "Python"; the alias points at that one
%% instead. A venv keeps its stub, which tells the interpreter where it is.
interpreter(Python) ->
    Bin = filename:dirname(Python),
    Venv =
        filelib:is_regular(filename:join(Bin, "pyvenv.cfg")) orelse
            filelib:is_regular(filename:join(filename:dirname(Bin), "pyvenv.cfg")),
    App = filename:join(filename:dirname(filename:dirname(target(Python, 40))), ?FRAMEWORK_APP),
    case os:type() =:= {unix, darwin} andalso not Venv andalso filelib:is_regular(App) of
        true -> App;
        false -> Python
    end.

target(Path, 0) ->
    Path;
target(Path, Hops) ->
    case file:read_link(Path) of
        {ok, Link} -> target(filename:absname(Link, filename:dirname(Path)), Hops - 1);
        _ -> Path
    end.

refresh(Python, Path) ->
    Temp =
        <<Path/binary, ".", (list_to_binary(os:getpid()))/binary, ".",
            (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
    try
        ok = filelib:ensure_dir(Path),
        ok = file:make_symlink(Python, Temp),
        ok = file:rename(Temp, Path),
        Path
    catch
        _:_ -> Python
    after
        file:delete(Temp)
    end.
