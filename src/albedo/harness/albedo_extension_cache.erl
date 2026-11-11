%% The installed extension declarations of a sealed build, decoded instead of
%% calling every extension's constructor on boot. Funs in the term refer to the
%% sealed beams by module, index and checksum, so the cache is only read beside
%% the exact build seal it was written with.
-module(albedo_extension_cache).
-export([load/0, write/2]).

-define(CACHE, <<".extensions.etf">>).
-define(SEAL, <<".build-digest">>).

load() ->
    case code:lib_dir(albedo) of
        {error, _} ->
            {error, nil};
        AppDir ->
            case
                {
                    file:read_file(filename:join(AppDir, ?SEAL), [raw]),
                    file:read_file(filename:join(AppDir, ?CACHE), [raw])
                }
            of
                {{ok, <<Digest:64/binary, $\n>>}, {ok, Cached}} ->
                    try binary_to_term(Cached) of
                        {Digest, Config} -> {ok, Config};
                        _ -> {error, nil}
                    catch
                        _:_ -> {error, nil}
                    end;
                _ ->
                    {error, nil}
            end
    end.

%% Writes the cache when two constructions under different user environments
%% agree; a declaration that captured HOME, PATH or the like is left uncached.
write(AppDir, Digest) ->
    Names = ["HOME", "ALBEDO_HOME", "USER", "PATH", "TMPDIR", "XDG_CONFIG_HOME"],
    Saved = [{Name, os:getenv(Name)} || Name <- Names],
    Construct = fun(Tag) ->
        [os:putenv(Name, "/albedo-seal-" ++ Tag ++ "/" ++ Name) || Name <- Names],
        'albedo@harness@extensions':declared()
    end,
    {First, Second} =
        try
            {Construct("a"), Construct("b")}
        after
            [restore(Name, Value) || {Name, Value} <- Saved]
        end,
    File = filename:join(AppDir, ?CACHE),
    case First =:= Second of
        true ->
            file:write_file(File, term_to_binary({Digest, First}));
        false ->
            _ = file:delete(File),
            {error, environment_dependent}
    end.

restore(Name, false) -> os:unsetenv(Name);
restore(Name, Value) -> os:putenv(Name, Value).
