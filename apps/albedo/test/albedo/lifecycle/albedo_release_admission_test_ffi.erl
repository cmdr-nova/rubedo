-module(albedo_release_admission_test_ffi).
-export([exercise/0]).

exercise() ->
    Path = filename:join(
        os:getenv("TMPDIR", "/tmp"),
        "albedo-admission-test-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(16)))
    ),
    try
        BinaryPath = unicode:characters_to_binary(Path),
        true = albedo_release_admission:background_permitted(<<>>),
        false = albedo_release_admission:background_permitted(BinaryPath),
        ok = file:write_file(Path, <<"invalid">>),
        false = albedo_release_admission:background_permitted(BinaryPath),
        ok = file:delete(Path),
        Gate = albedo_release_admission:start(unicode:characters_to_binary(Path)),
        {true, false, 0, false} = albedo_release_admission:status(Gate),
        rejected = albedo_release_admission:admit(Gate, fun() -> accepted end, fun() -> rejected end),
        ok = file:write_file(Path, <<"open\n">>),
        true = albedo_release_admission:background_permitted(BinaryPath),
        accepted = albedo_release_admission:admit(Gate, fun() -> accepted end, fun() -> rejected end),
        Parent = self(),
        Worker = spawn(fun() ->
            albedo_release_admission:admit(
                Gate,
                fun() ->
                    Parent ! entered,
                    receive
                        finish -> ok
                    end
                end,
                fun() -> error(rejected) end
            ),
            Parent ! finished
        end),
        receive
            entered -> ok
        after 2000 -> error(no_entry)
        end,
        {true, true, 1, false} = albedo_release_admission:status(Gate),
        ok = file:write_file(Path ++ ".next", <<"closed\n">>),
        ok = file:rename(Path ++ ".next", Path),
        false = albedo_release_admission:background_permitted(BinaryPath),
        {true, false, 1, false} = albedo_release_admission:status(Gate),
        rejected = albedo_release_admission:admit(Gate, fun() -> accepted end, fun() -> rejected end),
        Worker ! finish,
        receive
            finished -> ok
        after 2000 -> error(no_finish)
        end,
        {true, false, 0, false} = albedo_release_admission:status(Gate),
        ok = file:write_file(Path, <<"open\n">>),
        Abandoned = spawn(fun() ->
            albedo_release_admission:admit(
                Gate,
                fun() ->
                    Parent ! abandoned,
                    receive
                        never -> ok
                    end
                end,
                fun() -> error(rejected) end
            )
        end),
        receive
            abandoned -> ok
        after 2000 -> error(no_entry)
        end,
        exit(Abandoned, kill),
        wait_uncertain(Gate, 100),
        rejected = albedo_release_admission:admit(Gate, fun() -> accepted end, fun() -> rejected end),
        ok = gen_server:stop(Gate),
        {true, false, 0, true} = albedo_release_admission:status(Gate),
        rejected = albedo_release_admission:admit(Gate, fun() -> accepted end, fun() -> rejected end),
        {false, true, 0, false} = albedo_release_admission:status(disabled),
        accepted = albedo_release_admission:admit(disabled, fun() -> accepted end, fun() ->
            rejected
        end),
        nil
    after
        file:delete(Path),
        file:delete(Path ++ ".next")
    end.

wait_uncertain(_Gate, 0) ->
    error(no_uncertainty);
wait_uncertain(Gate, Attempts) ->
    case albedo_release_admission:status(Gate) of
        {true, false, 0, true} ->
            ok;
        _ ->
            timer:sleep(20),
            wait_uncertain(Gate, Attempts - 1)
    end.
