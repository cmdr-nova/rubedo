%% Pure HTTP API encoding and decoding shared by the daemon and extensions.
-module(albedo_sdk_http_api).
-export([
    parse/1,
    encode/1,
    timestamp/1,
    etag/1,
    validate_id/2,
    page_token/3,
    page_state/3,
    content_slice/3,
    accept/2,
    media_range/1
]).

parse(Bytes) ->
    try
        Push = fun(Key, Value, Acc) ->
            case maps:is_key(Key, Acc) of
                true -> error(duplicate_key);
                false -> Acc#{Key => Value}
            end
        end,
        {Value, _, Rest} = json:decode(Bytes, nil, #{
            object_start => fun(_) -> #{} end,
            object_push => Push,
            object_finish => fun(Acc, Parent) -> {Acc, Parent} end
        }),
        case string:trim(Rest) of
            <<>> -> {ok, Value};
            _ -> {error, <<"JSON has trailing content">>}
        end
    catch
        error:duplicate_key -> {error, <<"JSON contains a duplicate key">>};
        _:_ -> {error, <<"request is not valid JSON">>}
    end.

encode(Value) -> iolist_to_binary(json:encode(Value)).

timestamp(Milliseconds) ->
    list_to_binary(
        calendar:system_time_to_rfc3339(
            max(0, Milliseconds),
            [{unit, millisecond}, {offset, "Z"}]
        )
    ).

%% A strong validator: the quoted SHA-256 of the encoded representation.
etag(Encoded) ->
    Hash = binary:encode_hex(crypto:hash(sha256, Encoded), lowercase),
    <<$", Hash/binary, $">>.

%% A client-chosen UUIDv7 identity whose timestamp lies within five minutes
%% ahead of and seven days behind the daemon clock.
validate_id(Id, Now) ->
    case
        re:run(Id, <<"^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$">>, [
            {capture, none}
        ])
    of
        match ->
            <<First:8/binary, "-", Second:4/binary, _/binary>> = Id,
            Timestamp = binary_to_integer(<<First/binary, Second/binary>>, 16),
            if
                Timestamp > Now + 300000 -> {error, <<"operation_future">>};
                Timestamp < Now - 604800000 -> {error, <<"operation_expired">>};
                true -> {ok, nil}
            end;
        _ ->
            {error, <<"operation_invalid">>}
    end.

%% Continuations carry only bounded projection state, authenticated against
%% their resource and query. No storage identifiers are accepted as cursors.
page_token(Secret, Binding, State) ->
    Payload = iolist_to_binary(
        json:encode(#{
            <<"binding">> => Binding,
            <<"state">> => State,
            <<"expires">> => erlang:system_time(millisecond) + 900000
        })
    ),
    Encoded = base64:encode(Payload, #{mode => urlsafe, padding => false}),
    Mac = crypto:mac(hmac, sha256, Secret, Encoded),
    <<Encoded/binary, ".", (base64:encode(Mac, #{mode => urlsafe, padding => false}))/binary>>.

page_state(Secret, Binding, Token) ->
    try
        true = is_binary(Token) andalso byte_size(Token) =< 16384,
        [Encoded, Signature] = binary:split(Token, <<".">>, [global]),
        Mac = base64:decode(Signature, #{mode => urlsafe, padding => false}),
        true = crypto:hash_equals(crypto:mac(hmac, sha256, Secret, Encoded), Mac),
        {ok, Payload} = parse(base64:decode(Encoded, #{mode => urlsafe, padding => false})),
        #{<<"binding">> := Binding, <<"state">> := State, <<"expires">> := Expires} = Payload,
        case Expires > erlang:system_time(millisecond) of
            true -> {ok, State};
            false -> {error, <<"continuation_expired">>}
        end
    catch
        _:_ -> {error, <<"invalid_continuation">>}
    end.

content_slice(Text, Offset, Limit) ->
    Size = byte_size(Text),
    case Offset >= 0 andalso Offset =< Size of
        false ->
            {error, <<"invalid content offset">>};
        true ->
            End = utf8_end(Text, min(Size, Offset + Limit), Size),
            {ok, {binary:part(Text, Offset, End - Offset), End, End =:= Size}}
    end.

utf8_end(_, End, End) ->
    End;
utf8_end(_, 0, _) ->
    0;
utf8_end(Text, End, Size) ->
    case binary:at(Text, End) band 16#c0 of
        16#80 -> utf8_end(Text, End - 1, Size);
        _ -> End
    end.

%% Rank supported representations while respecting a specific q=0 exclusion
%% over a less-specific wildcard. JSON wins a tie so */* never starts a stream.
accept(Header, Live) ->
    try
        true = byte_size(Header) =< 8192,
        Ranges = [
            media_range(string:trim(Part))
         || Part <- binary:split(Header, <<",">>, [global])
        ],
        JSON = media_quality(<<"application/json">>, Ranges),
        SSE =
            case Live of
                true -> media_quality(<<"text/event-stream">>, Ranges);
                false -> 0
            end,
        case {JSON, SSE} of
            {0, 0} -> {error, <<"Unsupported response media type">>};
            _ -> {ok, SSE > JSON}
        end
    catch
        _:_ -> {error, <<"Invalid Accept header">>}
    end.

media_range(Range) ->
    [Type | Params] = binary:split(string:lowercase(Range), <<";">>, [global]),
    Media = string:trim(Type),
    true = byte_size(Media) > 0,
    Qualities = [
        string:trim(Value)
     || Param <- Params,
        [Key, Value] <- [binary:split(string:trim(Param), <<"=">>)],
        Key =:= <<"q">>
    ],
    Quality =
        case Qualities of
            [] -> 1000;
            [Value] -> quality(Value)
        end,
    {Media, Quality}.

quality(<<"1">>) ->
    1000;
quality(<<"0">>) ->
    0;
quality(<<"1.", Rest/binary>>) ->
    true = byte_size(Rest) =< 3,
    true = lists:all(fun(C) -> C =:= $0 end, binary_to_list(Rest)),
    1000;
quality(<<"0.", Rest/binary>>) ->
    true = byte_size(Rest) > 0 andalso byte_size(Rest) =< 3,
    true = lists:all(fun(C) -> C >= $0 andalso C =< $9 end, binary_to_list(Rest)),
    binary_to_integer(<<Rest/binary, (binary:copy(<<"0">>, 3 - byte_size(Rest)))/binary>>).

media_quality(Media, Ranges) ->
    [Type, _] = binary:split(Media, <<"/">>),
    Wildcard = <<Type/binary, "/*">>,
    Matches = [
        {
            case Range of
                Media -> 2;
                Wildcard -> 1;
                _ -> 0
            end,
            Quality
        }
     || {Range, Quality} <- Ranges,
        Range =:= Media orelse Range =:= Wildcard orelse Range =:= <<"*/*">>
    ],
    case Matches of
        [] ->
            0;
        _ ->
            {Specificity, _} = lists:max(Matches),
            lists:max([Quality || {S, Quality} <- Matches, S =:= Specificity])
    end.
