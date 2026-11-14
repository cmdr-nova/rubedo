-module(albedo_helper_test_support).
-export([with_directory/1, gone/2, cancel_when_ready/2]).

%% Runs Body in a fresh directory under the test run's TMPDIR, the
%% verifier command's working directory.
with_directory(Body) ->
    Dir = filename:join(
        os:getenv("TMPDIR", "/tmp"),
        "helper-" ++ integer_to_list(erlang:unique_integer([positive]))
    ),
    ok = file:make_dir(Dir),
    try
        Body(unicode:characters_to_binary(Dir))
    after
        file:del_dir_r(Dir)
    end.

%% True once the process has exited (a zombie counts), polling for up to
%% Wait milliseconds: a killed process is reaped asynchronously.
gone(OsPid, Wait) ->
    Stat = string:trim(os:cmd("ps -o stat= -p " ++ integer_to_list(OsPid))),
    case Stat =:= "" orelse hd(Stat) =:= $Z of
        true ->
            true;
        false when Wait =< 0 ->
            false;
        false ->
            timer:sleep(50),
            gone(OsPid, Wait - 50)
    end.

cancel_when_ready(Request, Ready) ->
    {Caller, Monitor} = spawn_monitor(fun() ->
        'albedo@harness@sdk@helper':run(<<"albedo_verifier.py">>, <<"verifier">>, Request, 300000)
    end),
    try
        await_ready(Ready, erlang:monotonic_time(millisecond) + 10000)
    after
        exit(Caller, kill),
        receive
            {'DOWN', Monitor, process, Caller, _} -> ok
        end
    end,
    nil.

await_ready(Path, Deadline) ->
    case file:read_file(Path) of
        {ok, _} ->
            ok;
        _ ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true ->
                    timer:sleep(10),
                    await_ready(Path, Deadline);
                false ->
                    error(helper_did_not_start_command)
            end
    end.
