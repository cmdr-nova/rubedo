-module(albedo_sdk_c_test_support).
-export([
    failed_write/1,
    memo_reclaimed/1,
    codex_legacy/1,
    zone/2,
    home/1,
    mode/1,
    unreadable_cache/1,
    memo_swept/1,
    webhook_headers/0
]).
-include_lib("kernel/include/file.hrl").

%% libc caches TZ, so calendar fixtures need a fresh VM for each zone.
zone(Zone, Function) ->
    Args =
        ["+S", "2", "-noshell", "-pa"] ++ code:get_path() ++
            ["-eval", "'harness@sdk_calendar_test':" ++ binary_to_list(Function) ++ "(), halt()."],
    Port = open_port(
        {spawn_executable, os:find_executable("erl")},
        [binary, exit_status, stderr_to_stdout, {args, Args}, {env, [{"TZ", binary_to_list(Zone)}]}]
    ),
    await(Port, <<>>).

await(Port, Output) ->
    receive
        {Port, {data, Bytes}} -> await(Port, <<Output/binary, Bytes/binary>>);
        {Port, {exit_status, 0}} -> nil;
        {Port, {exit_status, Status}} -> error({calendar_fixture_failed, Status, Output})
    after 15000 ->
        port_close(Port),
        error(calendar_fixture_timeout)
    end.

home(Run) ->
    Path = filename:join(
        "/tmp", "albedo-sdk-c-" ++ integer_to_list(erlang:unique_integer([positive]))
    ),
    ok = file:make_dir(Path),
    try
        Run(list_to_binary(Path))
    after
        file:del_dir_r(Path)
    end.

mode(Path) ->
    {ok, #file_info{mode = Mode}} = file:read_file_info(Path),
    Mode band 8#777.

%% A symlink loop makes reading fail even as root. Renaming a new cache over
%% the symlink would still succeed, so a failed read must prevent the write.
unreadable_cache(Home) ->
    Path = filename:join(Home, <<"bedrock-inference-profiles.json">>),
    ok = file:make_symlink(Path, Path),
    'albedo@harness@extensions@bedrock@profiles':save(Home, <<"new">>, <<"model">>),
    {ok, Target} = file:read_link(Path),
    Path = unicode:characters_to_binary(Target),
    nil.

%% sdk/memo's owner is a Gleam actor named albedo_sdk_memo. Its messages
%% arrive as {Name, Message}, and its state is {state, Namespaces, Writes}.
memo_swept(Namespace) ->
    albedo_sdk_memo ! {albedo_sdk_memo, sweep},
    not maps:is_key(Namespace, memo_namespaces()).

memo_namespaces() ->
    {state, Namespaces, _} = sys:get_state(albedo_sdk_memo),
    Namespaces.

webhook_headers() ->
    [
        false = 'albedo@harness@extensions@webhooks@ledger':verify(<<>>, Header, <<>>, <<>>)
     || Header <- [nil, [], #{}, 12]
    ],
    nil.

codex_legacy(Home) ->
    Canonical = <<Home/binary, "/", 195, 169>>,
    Legacy = unicode:characters_to_binary(binary_to_list(Canonical)),
    Name = <<"codex-models.json">>,
    Bytes = <<"{\"clientVersion\":\"fixture\",\"accounts\":{}}">>,
    ok = filelib:ensure_dir(filename:join(Legacy, Name)),
    ok = file:write_file(filename:join(Legacy, Name), Bytes),
    [] = 'albedo@harness@extensions@codex@catalog':listed(Canonical),
    {ok, Bytes} = file:read_file(filename:join(Canonical, Name)),
    nil.

memo_reclaimed(Namespace) ->
    await_reclaimed(Namespace, erlang:monotonic_time(millisecond) + 5000).

await_reclaimed(Namespace, Deadline) ->
    case maps:is_key(Namespace, memo_namespaces()) of
        false ->
            true;
        true ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true ->
                    timer:sleep(10),
                    await_reclaimed(Namespace, Deadline);
                false ->
                    false
            end
    end.

failed_write(Home) ->
    Destination = filename:join(Home, <<"cache">>),
    ok = file:make_dir(Destination),
    Marker = filename:join(Destination, <<"existing">>),
    ok = file:write_file(Marker, <<"preserved">>),
    {error, nil} = 'albedo@harness@sdk@file':home_write(Home, <<"cache">>, <<"replacement">>),
    {ok, <<"preserved">>} = file:read_file(Marker),
    {ok, ["cache"]} = file:list_dir(Home),
    nil.
