%% The process half of the direnv extension: finds direnv and runs `status`
%% and `allow` with the environment the session's kernel gets, so both read and
%% write the same allow list the kernel's `direnv export` checks.
-module(albedo_direnv).

-export([executable/0, status/2, allow/2]).

-define(TIMEOUT_MS, 10000).
-define(OUTPUT_CAP, 1048576).

%% Where a package manager puts direnv when the daemon was started with a thin
%% PATH (a GUI or launchd start never ran the user's profile). Tried after PATH.
-define(FALLBACKS, ["/opt/homebrew/bin", "/usr/local/bin", "/run/current-system/sw/bin",
                    "/nix/var/nix/profiles/default/bin", "~/.nix-profile/bin"]).

%% {some, Path} for the direnv the daemon would run, or none.
executable() ->
    case os:find_executable("direnv") of
        false -> fallback(?FALLBACKS);
        Path -> {some, unicode:characters_to_binary(Path)}
    end.

fallback([]) -> none;
fallback([Directory | Rest]) ->
    Path = filename:join(expand(Directory), "direnv"),
    case filelib:is_regular(Path) of
        true -> {some, unicode:characters_to_binary(Path)};
        false -> fallback(Rest)
    end.

%% `direnv status --json` run in Directory: its stdout, or why it failed.
status(Exe, Directory) ->
    run(Exe, [<<"status">>, <<"--json">>], expand(Directory), []).

%% `direnv allow Path`: nil, or what direnv said.
allow(Exe, Path) ->
    case run(Exe, [<<"allow">>, Path], expand(filename:dirname(Path)), [stderr_to_stdout]) of
        {ok, _} -> {ok, nil};
        {error, Reason} -> {error, Reason}
    end.

run(Exe, Args, Directory, Options) ->
    try open_port({spawn_executable, binary_to_list(Exe)},
                  [{args, [binary_to_list(A) || A <- Args]}, {cd, Directory},
                   {env, albedo_python:clean_environment()},
                   exit_status, binary, hide | Options]) of
        Port -> drain(Port, [], 0, erlang:monotonic_time(millisecond) + ?TIMEOUT_MS)
    catch
        error:Reason -> {error, unicode:characters_to_binary(io_lib:format("~p", [Reason]))}
    end.

drain(Port, Acc, Size, Deadline) ->
    Remaining = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, _}} when Size >= ?OUTPUT_CAP -> drain(Port, Acc, Size, Deadline);
        {Port, {data, Data}} -> drain(Port, [Data | Acc], Size + byte_size(Data), Deadline);
        {Port, {exit_status, 0}} -> {ok, iolist_to_binary(lists:reverse(Acc))};
        {Port, {exit_status, _}} ->
            case string:trim(iolist_to_binary(lists:reverse(Acc))) of
                <<>> -> {error, <<"direnv failed">>};
                Said -> {error, Said}
            end
    after Remaining ->
        albedo_usage_core:kill(Port),
        {error, <<"direnv did not answer within 10 s">>}
    end.

expand([$~ | Rest]) -> os:getenv("HOME", "/") ++ Rest;
expand(<<"~", Rest/binary>>) -> os:getenv("HOME", "/") ++ binary_to_list(Rest);
expand(Path) when is_binary(Path) -> unicode:characters_to_list(Path);
expand(Path) -> Path.
