-module(albedo_images).
-export([migrate/2]).

%% One legacy row, rewritten: {rewrite, Payload, Blobs} when it held inline images
%% that moved to the image table, keep otherwise (including rows that do not
%% decode, which are left for the loader to report).
migrate(Payload, Read) ->
    maybe
        {ok, Input} ?= albedo_transcript_codec:unpack(Payload, Read),
        {Stored, [_ | _] = Blobs} ?= albedo_image_codec:externalize(Input, Read),
        {rewrite, albedo_transcript_codec:pack(Stored), Blobs}
    else
        _ -> keep
    end.
