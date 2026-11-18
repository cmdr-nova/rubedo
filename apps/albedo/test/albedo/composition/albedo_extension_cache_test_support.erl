%% Writes a sealed-build extension cache into a scratch app directory and
%% reads it back, the way a sealed daemon boots from it.
-module(albedo_extension_cache_test_support).
-export([write_and_read/0, set_env/2, with_overrides/1]).

-define(DIGEST, <<"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef">>).

write_and_read() ->
    Dir = filename:join(
        os:getenv("TMPDIR", "/tmp"),
        "extension-cache-" ++ integer_to_list(erlang:unique_integer([positive]))
    ),
    ok = filelib:ensure_path(Dir),
    try
        case
            'albedo@composition@extension_cache':write(
                unicode:characters_to_binary(Dir),
                ?DIGEST,
                fun 'albedo@composition@extensions':declared/0
            )
        of
            {ok, nil} ->
                {ok, Bytes} = file:read_file(filename:join(Dir, ".extensions.etf")),
                {?DIGEST, Config} = binary_to_term(Bytes),
                {ok, Config};
            {error, Reason} ->
                {error, unicode:characters_to_binary(io_lib:format("~p", [Reason]))}
        end
    after
        file:del_dir_r(Dir)
    end.

set_env(Name, Value) ->
    os:putenv(unicode:characters_to_list(Name), unicode:characters_to_list(Value)),
    nil.

with_overrides(Body) ->
    Names = ["COPILOT_GITHUB_WEB", "OPENCODE_CONSOLE_SERVER"],
    Saved = [{Name, os:getenv(Name)} || Name <- Names],
    try
        albedo_sdk_io_test_support:with_unreachable(Body)
    after
        [
            case Value of
                false -> os:unsetenv(Name);
                _ -> os:putenv(Name, Value)
            end
         || {Name, Value} <- Saved
        ]
    end.
