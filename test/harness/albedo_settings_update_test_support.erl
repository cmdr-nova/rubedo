%% Environment-sensitive SDK fixtures run in a disposable VM, as do the
%% Bedrock catalog fixtures. No daemon, global environment edits, or lock mocks.
-module(albedo_settings_update_test_support).
-export([fixtures/0, isolated/0, write/1, read/0, concurrent/1]).

fixtures() ->
    Args =
        ["+S", "2:2", "+SDcpu", "1", "+SDio", "1", "+A", "1", "-pa"] ++
            code:get_path() ++
            [
                "-noshell",
                "-eval",
                "albedo_settings_update_test_support:isolated(), halt(0)."
            ],
    Port = open_port(
        {spawn_executable, os:find_executable("erl")},
        [binary, exit_status, use_stdio, stderr_to_stdout, {args, Args}]
    ),
    await(Port, <<>>).

await(Port, Output) ->
    receive
        {Port, {data, Bytes}} -> await(Port, <<Output/binary, Bytes/binary>>);
        {Port, {exit_status, 0}} -> true;
        {Port, {exit_status, Status}} -> error({settings_fixture_failed, Status, Output})
    after 30000 ->
        port_close(Port),
        error({settings_fixture_timeout, Output})
    end.

isolated() ->
    Dir = filename:join(
        os:getenv("TMPDIR", "/tmp"),
        "settings-update-" ++ os:getpid()
    ),
    ok = file:make_dir(Dir),
    try
        true = os:putenv("ALBEDO_HOME", Dir),
        nil = 'harness@settings_update_test':verify()
    after
        file:del_dir_r(Dir)
    end.

write(Bytes) ->
    ok = file:write_file(path(), Bytes),
    nil.

read() ->
    {ok, Bytes} = file:read_file(path()),
    Bytes.

path() -> filename:join('albedo@harness@sdk@settings':home(), <<"extensions.json">>).

%% Hold the first update until the mutex owner has queued the second writer.
%% Only this disposable VM traces the lock's queue boundary.
concurrent(Update) ->
    Parent = self(),
    First = spawn_link(fun() ->
        Result = Update(fun(Count) ->
            Parent ! {self(), entered},
            receive
                release -> {ok, Count + 1}
            after 10000 -> error(no_release)
            end
        end),
        Parent ! {self(), Result}
    end),
    receive
        {First, entered} -> ok
    after 5000 -> error(first_not_entered)
    end,
    Second = spawn_link(fun() ->
        receive
            go -> ok
        end,
        Parent ! {self(), Update(fun(Count) -> {ok, Count + 1} end)}
    end),
    Lock = whereis(albedo_process_lock),
    erlang:trace_pattern({albedo_process@lock, loop, 1}, true, [local]),
    erlang:trace(Lock, true, [call, {tracer, Parent}]),
    try
        Second ! go,
        await_queued(Lock, Second),
        First ! release,
        receive
            {First, {ok, 1}} -> ok
        after 5000 -> error(first_failed)
        end,
        receive
            {Second, {ok, 2}} -> nil
        after 5000 -> error(second_lost_update)
        end
    after
        erlang:trace(Lock, false, [call]),
        erlang:trace_pattern({albedo_process@lock, loop, 1}, false, [local]),
        unlink(First),
        unlink(Second),
        exit(First, kill),
        exit(Second, kill)
    end.

await_queued(Lock, Writer) ->
    receive
        {trace, Lock, call, {albedo_process@lock, loop, [Locks]}} ->
            %% Each held key is {held, Holder, Monitor, Waiting}, and each
            %% waiter {waiter, Pid, Tag, Granted}, as lock.gleam's types spell.
            Queued = lists:any(
                fun({_Key, {held, _Holder, _Monitor, Waiting}}) ->
                    lists:keymember(Writer, 2, Waiting)
                end,
                maps:to_list(Locks)
            ),
            case Queued of
                true -> ok;
                false -> await_queued(Lock, Writer)
            end
    after 5000 -> error(second_not_waiting)
    end.
