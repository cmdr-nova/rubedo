-module(albedo_acp).
-export([
    sha256/1,
    secure_compare/2,
    hmac/2,
    fingerprint_key/1,
    percent_decode/1,
    attachments_name/0
]).

sha256(Data) -> crypto:hash(sha256, Data).

secure_compare(Left, Right) when byte_size(Left) =:= byte_size(Right) ->
    crypto:hash_equals(Left, Right);
secure_compare(_, _) ->
    false.

hmac(Key, Data) -> crypto:mac(hmac, sha256, Key, Data).

attachments_name() -> albedo_acp_attachments.

%% 32 random bytes, created once with mode 0600 and never rotated: creation
%% receipts outlive daemon restarts, and their fingerprints must still match.
fingerprint_key(Home) ->
    Path = filename:join(unicode:characters_to_list(Home), "acp-fingerprint.key"),
    case file:read_file(Path) of
        {ok, Key} when byte_size(Key) =:= 32 -> {ok, Key};
        {ok, _} -> {error, <<"ACP fingerprint key is malformed">>};
        {error, enoent} -> create_key(Path);
        {error, _} -> {error, <<"ACP fingerprint key is unreadable">>}
    end.

create_key(Path) ->
    Key = crypto:strong_rand_bytes(32),
    Temporary = Path ++ ".tmp." ++ integer_to_list(erlang:unique_integer([positive])),
    Written =
        case file:open(Temporary, [write, raw, binary, exclusive]) of
            {ok, Device} ->
                ok = file:change_mode(Temporary, 8#600),
                Result = file:write(Device, Key),
                _ = file:sync(Device),
                ok = file:close(Device),
                Result;
            Error ->
                Error
        end,
    %% A hard link fails when another process created the key first; the
    %% first key then wins and this one is discarded.
    Outcome =
        case Written of
            ok ->
                case file:make_link(Temporary, Path) of
                    ok -> {ok, Key};
                    {error, eexist} -> fingerprint_key_existing(Path);
                    {error, _} -> {error, <<"ACP fingerprint key cannot be created">>}
                end;
            _ ->
                {error, <<"ACP fingerprint key cannot be created">>}
        end,
    _ = file:delete(Temporary),
    Outcome.

fingerprint_key_existing(Path) ->
    case file:read_file(Path) of
        {ok, Key} when byte_size(Key) =:= 32 -> {ok, Key};
        _ -> {error, <<"ACP fingerprint key is unreadable">>}
    end.

%% RFC 3986 path decoding, once: `+` is literal and a malformed escape fails.
percent_decode(Path) ->
    try {ok, unicode:characters_to_binary(decode(Path, <<>>))} of
        {ok, Decoded} when is_binary(Decoded) -> {ok, Decoded};
        _ -> {error, nil}
    catch
        _:_ -> {error, nil}
    end.

decode(<<$%, High, Low, Rest/binary>>, Acc) ->
    decode(Rest, <<Acc/binary, (list_to_integer([High, Low], 16))>>);
decode(<<$%, _/binary>>, _) ->
    error(bad_escape);
decode(<<Char, Rest/binary>>, Acc) ->
    decode(Rest, <<Acc/binary, Char>>);
decode(<<>>, Acc) ->
    Acc.
