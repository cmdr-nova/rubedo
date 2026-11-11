-module(owner_supervision_test_support).
-export([with_cleanup/2, with_marker/1, await_marker/2]).

with_cleanup(Cleanup, Body) ->
    try
        Body()
    after
        Cleanup()
    end.

with_marker(Body) ->
    Dir = filename:join(
        <<"/tmp">>,
        iolist_to_binary([
            "albedo-native-entry-",
            os:getpid(),
            "-",
            integer_to_list(erlang:unique_integer([positive, monotonic]))
        ])
    ),
    ok = file:make_dir(Dir),
    Path = filename:join(Dir, <<"entered">>),
    try
        Body(Path)
    after
        file:delete(Path),
        file:del_dir(Dir)
    end.

await_marker(Path, TimeoutMs) ->
    wait_marker(Path, erlang:monotonic_time(millisecond) + TimeoutMs).

wait_marker(Path, Deadline) ->
    case file:read_file(Path) of
        {ok, <<"entered">>} ->
            true;
        _ ->
            Remaining = Deadline - erlang:monotonic_time(millisecond),
            case Remaining > 0 of
                true ->
                    receive
                    after min(10, Remaining) -> wait_marker(Path, Deadline)
                    end;
                false ->
                    false
            end
    end.
