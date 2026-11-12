-module(albedo_sdk_image).
-export([jpeg_ends/1, load_all/2, legacy_fingerprint/1]).

%% JPEG entropy data stuffs 0xFF, so it cannot forge this end marker.
jpeg_ends(Bytes) -> binary:match(Bytes, <<16#FF, 16#D9>>) =/= nomatch.

load_all(Images, Read) ->
    case albedo_image_codec:results([albedo_image_codec:load(I, Read) || I <- Images]) of
        {ok, Loaded} -> {ok, Loaded};
        error -> {error, nil}
    end.

legacy_fingerprint(Inputs) ->
    case albedo_image_codec:legacy(Inputs) of
        {ok, Term} -> {ok, albedo_compaction:term_hash(Term)};
        Error -> Error
    end.
