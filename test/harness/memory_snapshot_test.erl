%% Exercises interrupted file/receipt boundaries that E2E cannot stop at
%% deterministically, and checks snapshot validation before any target writes.
-module(memory_snapshot_test).
-export([merge_retry_test/0, recovery_test/0, validation_test/0, export_test/0]).

merge_retry_test() ->
    fixture(fun(W, Root) ->
        {ok, _} = 'albedo@harness@extensions@memory@files':save(W, <<"target">>),
        S =
            {snapshot, <<"host:/missing/source">>, [
                {<<"memory.md">>, <<"source">>},
                {<<"journal/2026-01-01.md">>, <<"day">>}
            ]},
        {ok, nil} = import(W, <<"t">>, S),
        {ok, Merged} = 'albedo@harness@extensions@memory@files':read(W),
        true =
            binary:match(
                Merged,
                <<"target\n\n## imported from host:/missing/source on 1970-01-01\n\nsource">>
            ) =/= nomatch,
        {ok, <<"day">>} = file:read_file(filename:join(Root, <<"journal/2026-01-01.md">>)),
        {ok, nil} = import(W, <<"t">>, S),
        {ok, Merged} = 'albedo@harness@extensions@memory@files':read(W),
        {error, _} = import(W, <<"t">>, {snapshot, <<"host:/missing/source">>, []}),
        {error, _} = import(W, <<"t">>, {snapshot, <<"different-source">>, []}),
        Changed = {snapshot, <<"host:/missing/source">>, [{<<"memory.md">>, <<"changed">>}]},
        {error, _} = import(W, <<"t">>, Changed),
        {ok, _} = 'albedo@harness@extensions@memory@files':save(W, <<"curated">>),
        {ok, nil} = import(W, <<"t">>, S),
        {ok, <<"curated">>} = 'albedo@harness@extensions@memory@files':read(W),
        {ok, nil} = import(W, <<"new-transfer">>, Changed)
    end).

recovery_test() ->
    fixture(fun(W, Root) ->
        Path = filename:join(Root, <<"memory.md">>),
        {ok, _} = 'albedo@harness@extensions@memory@files':save(W, <<"before">>),
        Pending = {1, {pending, [{<<"key">>, <<"digest">>}], <<"before">>, <<"after">>}},
        ok = file:write_file(<<Path/binary, ".imports">>, term_to_binary(Pending)),
        {ok, _} = 'albedo@harness@extensions@memory@files':append(W, <<"note">>),
        {ok, <<"after\nnote\n">>} = 'albedo@harness@extensions@memory@files':read(W),
        %% Payload rename succeeded but receipt commit did not.
        ok = file:write_file(Path, <<"after">>),
        ok = file:write_file(<<Path/binary, ".imports">>, term_to_binary(Pending)),
        {ok, _} = 'albedo@harness@extensions@memory@files':save(W, <<"curated">>),
        {ok, <<"curated">>} = 'albedo@harness@extensions@memory@files':read(W),
        %% An external edit must not be overwritten during recovery.
        ok = file:write_file(<<Path/binary, ".imports">>, term_to_binary(Pending)),
        {error, _} = 'albedo@harness@extensions@memory@files':save(W, <<"lost">>),
        {ok, <<"curated">>} = 'albedo@harness@extensions@memory@files':read(W),
        ok = file:write_file(<<Path/binary, ".imports">>, <<"corrupt">>),
        {error, _} = 'albedo@harness@extensions@memory@files':append(W, <<"lost">>)
    end).

validation_test() ->
    fixture(fun(W, Root) ->
        Good = {<<"memory.md">>, <<"first">>},
        Bad = [
            [Good, {<<"../escape.md">>, <<"bad">>}],
            [Good, Good],
            [{<<"memory.md">>, <<255>>}],
            [{<<"memory.md">>, binary:copy(<<"x">>, 1048577)}]
        ],
        lists:foreach(
            fun(Files) ->
                {error, _} = import(W, <<"invalid">>, {snapshot, <<"source">>, Files}),
                false = filelib:is_file(filename:join(Root, <<"memory.md">>))
            end,
            Bad
        ),
        Huge = [
            {
                iolist_to_binary(io_lib:format("journal/2026-01-~2..0B.md", [N])),
                binary:copy(<<"x">>, 1048576)
            }
         || N <- lists:seq(1, 17)
        ],
        {error, _} = import(W, <<"huge">>, {snapshot, <<"source">>, Huge}),
        false = filelib:is_file(filename:join(Root, <<"memory.md">>)),
        Full = binary:copy(<<"x">>, 1048576),
        {ok, _} = 'albedo@harness@extensions@memory@files':save(W, Full),
        {error, _} = import(W, <<"merged-limit">>, {snapshot, <<"source">>, [Good]}),
        {ok, Full} = 'albedo@harness@extensions@memory@files':read(W)
    end).

export_test() ->
    fixture(fun(W, Root) ->
        {ok, {snapshot, W, []}} = 'albedo@harness@extensions@memory@files':export_snapshot(W),
        {ok, _} = 'albedo@harness@extensions@memory@files':journal(W, <<"2026-01-01">>, <<"day">>),
        ok = file:write_file(filename:join(Root, <<"journal/other.md">>), <<"ignore">>),
        {ok, {snapshot, W, [{<<"journal/2026-01-01.md">>, <<"day\n">>}]}} = 'albedo@harness@extensions@memory@files':export_snapshot(
            W
        ),
        Path = filename:join(Root, <<"journal/2026-01-02.md">>),
        Pending = {1, {pending, [{<<"key">>, <<"digest">>}], <<>>, <<"recovered">>}},
        ok = file:write_file(<<Path/binary, ".imports">>, term_to_binary(Pending)),
        {ok, {snapshot, W, [_, {<<"journal/2026-01-02.md">>, <<"recovered">>}]}} = 'albedo@harness@extensions@memory@files':export_snapshot(
            W
        )
    end).

import(W, Transfer, S) ->
    'albedo@harness@extensions@memory@files':import_snapshot(W, <<"origin">>, Transfer, S, 0).

fixture(Fun) ->
    W =
        <<"snapshot-test-host:/missing/",
            (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
    Slug = re:replace(W, <<"[^A-Za-z0-9]">>, <<"-">>, [global, unicode, {return, binary}]),
    Root = filename:join(['albedo@harness@sdk@settings':home(), <<"memories">>, Slug]),
    try
        Fun(W, Root)
    after
        file:del_dir_r(Root)
    end.
