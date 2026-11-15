-module(albedo_openai_json).

%% Coalesces encoded request JSON. This stays Erlang because it walks untyped
%% iodata, telling binaries, byte integers, nested lists, and the transport's
%% {albedo_image, Size, Read} placeholders apart with guards. A Gleam version
%% would test every fragment through Dynamic on the request-encoding hot path.
-export([flatten/1]).

%% Binaries at least this large cross process boundaries by reference.
-define(SHARED, 512).

%% One encoded input as iodata with its small fragments coalesced. Encoding
%% leaves thousands of tiny pieces (keys, quotes, escape-split slices) that are
%% deep-copied whenever the request is sent to the HTTP connection process;
%% large binaries (message text, image data) stay as references, uncopied.
flatten(Json) -> coalesce(Json, [], [], []).

coalesce([], [], Small, Out) ->
    lists:reverse(emit(Small, Out));
coalesce([], [Next | Stack], Small, Out) ->
    coalesce(Next, Stack, Small, Out);
coalesce([H | T], Stack, Small, Out) ->
    coalesce(H, [T | Stack], Small, Out);
coalesce(B, Stack, Small, Out) when is_binary(B), byte_size(B) >= ?SHARED ->
    coalesce([], Stack, [], [B | emit(Small, Out)]);
coalesce({albedo_image, _, _} = Image, Stack, Small, Out) ->
    coalesce([], Stack, [], [Image | emit(Small, Out)]);
coalesce(Piece, Stack, Small, Out) ->
    coalesce([], Stack, [Piece | Small], Out).

emit([], Out) -> Out;
emit(Small, Out) -> [iolist_to_binary(lists:reverse(Small)) | Out].
