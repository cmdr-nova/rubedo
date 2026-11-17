%% A Python kernel can hold a file open while concurrent input admissions
%% publish the same path. HTTP E2E cannot pause that OS reader deterministically;
%% this descriptor invariant catches in-place truncation without a timing race.
-module(albedo_attachment_storage_test).
-include_lib("eunit/include/eunit.hrl").

replacement_keeps_open_readers_on_complete_snapshot_test() ->
    Dir = filename:join(
        os:getenv("TMPDIR", "/tmp"),
        "albedo-attachment-storage-" ++ os:getpid() ++ "-" ++
            integer_to_list(erlang:unique_integer([positive]))
    ),
    Path = unicode:characters_to_binary(filename:join(Dir, "attachment.txt")),
    {ok, nil} = 'albedo@attachments@pastes':save(Path, <<"original bytes">>),
    {ok, Reader} = file:open(Path, [read, binary, raw]),
    try
        ?assertEqual({ok, nil}, 'albedo@attachments@pastes':save(Path, <<"replacement bytes">>)),
        ?assertEqual({ok, <<"replacement bytes">>}, file:read_file(Path)),
        ?assertEqual({ok, <<"original bytes">>}, file:read(Reader, 64))
    after
        file:close(Reader),
        file:del_dir_r(Dir)
    end.
