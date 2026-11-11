-module(albedo_operations).
-export([validate_id/2, decode_display/1, fingerprint/1]).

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

%% Record tags must exist before safe ETF decoding in a restarted VM.
%% Displays saved before messages held several images carry an option; those
%% saved before title text or attached files lack the field.
decode_display(Payload) ->
    Saved = binary_to_term(Payload, [safe]),
    Current =
        case Saved of
            {display, _, _, _, _, _} ->
                erlang:append_element(erlang:append_element(Saved, none), []);
            {display, _, _, _, _, _, _} ->
                erlang:append_element(Saved, []);
            _ ->
                Saved
        end,
    case Current of
        {display, Text, Source, ClientId, OperationId, Images, TitleText, Files} when
            is_binary(Text), is_binary(Source), is_binary(ClientId), is_list(Files)
        ->
            case OperationId of
                none -> ok;
                {some, Id} when is_binary(Id) -> ok
            end,
            Listed =
                case Images of
                    none -> [];
                    {some, Image} -> [Image];
                    _ when is_list(Images) -> Images
                end,
            [ok = image_metadata(Image) || Image <- Listed],
            [ok = file_metadata(File) || File <- Files],
            {display, Text, Source, ClientId, OperationId, Listed, TitleText, Files}
    end.

file_metadata({file_metadata, Name, Bytes}) when is_binary(Name), is_integer(Bytes) ->
    ok.

image_metadata({image_metadata, Mime, Width, Height, Bytes}) when
    is_binary(Mime), is_integer(Width), is_integer(Height), is_integer(Bytes)
->
    ok.

fingerprint(Encoded) ->
    Hash = binary:encode_hex(crypto:hash(sha256, Encoded), lowercase),
    <<$", Hash/binary, $">>.
