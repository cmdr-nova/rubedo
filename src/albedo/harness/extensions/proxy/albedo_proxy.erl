-module(albedo_proxy).
-export([pack/1, unpack/1, log_unknown_fields/1]).

log_unknown_fields([]) ->
    nil;
log_unknown_fields(Names) ->
    logger:debug("proxy ignored request fields: ~p", [Names]),
    nil.

-define(MAX_STATE, 4194304).

%% Provider state made safe for a tool-call id: [A-Za-z0-9_-] only.
pack(Json) -> base64:encode(zlib:compress(Json), #{mode => urlsafe, padding => false}).

unpack(Text) ->
    try
        Compressed = base64:decode(Text, #{mode => urlsafe, padding => false}),
        Z = zlib:open(),
        try
            ok = zlib:inflateInit(Z),
            Inflated = bounded(Z, zlib:safeInflate(Z, Compressed), []),
            %% Raises unless the stream ended with a matching checksum, so a
            %% client that truncated or rewrote the id gets the portable path.
            ok = zlib:inflateEnd(Z),
            Inflated
        after
            zlib:close(Z)
        end
    catch
        _:_ -> {error, nil}
    end.

%% Refuses state that inflates past the bound instead of allocating it.
bounded(Z, {continue, Chunk}, Acc) ->
    case iolist_size([Acc, Chunk]) > ?MAX_STATE of
        true -> {error, nil};
        false -> bounded(Z, zlib:safeInflate(Z, []), [Acc, Chunk])
    end;
bounded(_, {finished, Chunk}, Acc) ->
    case iolist_size([Acc, Chunk]) > ?MAX_STATE of
        true -> {error, nil};
        false -> {ok, iolist_to_binary([Acc, Chunk])}
    end.
