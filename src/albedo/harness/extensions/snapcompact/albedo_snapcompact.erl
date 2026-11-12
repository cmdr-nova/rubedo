%% Native rendering, hashing and argument formatting for Snapcompact.
%% Archive scanning and pagination belong to its Gleam extension.
-module(albedo_snapcompact).
-export([render_frames/4, sha256/1, format_args/1]).

%% Renders every chunk in one subprocess (the font is parsed once) and
%% returns, in order, {Width, Height, DecodedBytes, Base64} per frame.
%% The CLI writes OUT/snap-N.png and prints one "image PATH WxH" line per
%% frame on stdout; stderr is merged in so failures explain themselves.
render_frames(Chunks, Advance, Pitch, Width) ->
    Scratch = albedo_render:scratch("albedo-snapcompact-"),
    try
        ok = file:make_dir(Scratch),
        Out = filename:join(Scratch, "out"),
        ok = file:make_dir(Out),
        _ = [
            file:write_file(
                filename:join(Scratch, lists:flatten(io_lib:format("~2..0B.txt", [N]))),
                Chunk
            )
         || {N, Chunk} <- lists:zip(lists:seq(1, length(Chunks)), Chunks)
        ],
        Args = [
            "--snapcompact-dir",
            Scratch,
            "--out",
            Out,
            "--advance",
            integer_to_list(Advance),
            "--pitch",
            integer_to_list(Pitch),
            "--width",
            integer_to_list(Width)
        ],
        case albedo_render:run(Args) of
            {ok, Output} ->
                collect_frames(Output, []);
            {error, Reason} ->
                {error, Reason}
        end
    catch
        _:_ ->
            {error, <<"frame rendering failed">>}
    after
        _ = file:del_dir_r(Scratch)
    end.

collect_frames(<<>>, Frames) ->
    case lists:reverse(Frames) of
        [] -> {error, <<"the renderer produced no frames">>};
        Rev -> {ok, Rev}
    end;
collect_frames(Output, Frames) ->
    case binary:split(Output, <<"\n">>) of
        [Line, Rest] ->
            case albedo_render:parse_image_line(Line) of
                {ok, Path, W, H} -> read_frame(Path, W, H, Rest, Frames);
                error -> {error, <<"unparseable renderer output">>}
            end;
        [Line] ->
            case albedo_render:parse_image_line(Line) of
                {ok, Path, W, H} -> read_frame(Path, W, H, <<>>, Frames);
                skip -> collect_frames(<<>>, Frames);
                error -> {error, <<"unparseable renderer output">>}
            end
    end.

read_frame(Path, W, H, Rest, Frames) ->
    case file:read_file(Path) of
        {ok, Png} ->
            collect_frames(Rest, [{W, H, byte_size(Png), base64:encode(Png)} | Frames]);
        _ ->
            {error, <<"the renderer produced no frame file">>}
    end.

sha256(Text) ->
    binary:encode_hex(crypto:hash(sha256, Text), lowercase).

%% A tool call's arguments, readably: pairs sorted by key so the archive is
%% deterministic, string values verbatim (their newlines become block cells),
%% other values as compact JSON. Undecodable arguments pass through raw.
format_args(Args) ->
    try
        case json:decode(Args) of
            Map when is_map(Map), map_size(Map) > 0 ->
                Pairs = [format_pair(K, V) || {K, V} <- lists:sort(maps:to_list(Map))],
                iolist_to_binary(lists:join(", ", Pairs));
            _ ->
                Args
        end
    catch
        _:_ -> Args
    end.

format_pair(K, V) when is_binary(V) ->
    <<K/binary, " = ", V/binary>>;
format_pair(K, V) ->
    %% json:encode returns iolists for compound values.
    Encoded =
        try
            iolist_to_binary(json:encode(V))
        catch
            _:_ -> <<"{?}">>
        end,
    <<K/binary, " = ", Encoded/binary>>.
