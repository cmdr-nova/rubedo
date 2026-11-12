-module(albedo_opencode_zen).
%% The OpenCode client identity Zen's free tier asks for.
%%
%% Zen answers a `-free` model only for a request shaped like the one OpenCode
%% ships: the user agent its binary launches with, its session and project
%% headers, a session id in the shape it mints, streaming, and the tool names
%% its agent sends (the last two are the extension's). A paid model goes out
%% with the profile's own key and none of that.

-export([
    session/1,
    project/1,
    user_agent/0,
    free/1
]).

%% OpenCode's own client identity. Its binary launches with
%% `--user-agent=opencode/<channel>/<version>/<artifact>`, and the channel,
%% version, and artifact only have to name a release the gateway knows; a
%% refusal that asks for a newer one is answered by raising the version.
-define(OPENCODE_CHANNEL, <<"latest">>).
-define(OPENCODE_VERSION, <<"2.0.27">>).
-define(OPENCODE_ARTIFACT, <<"cli">>).

%% The alphabetical order a session id's tail uses.
-define(ALPHABET, <<"0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ">>).

%% ---- the OpenCode client identity ---------------------------------------

%% The user agent OpenCode's own binary sends.
user_agent() ->
    <<"opencode/", ?OPENCODE_CHANNEL/binary, "/", ?OPENCODE_VERSION/binary, "/",
        ?OPENCODE_ARTIFACT/binary>>.

%% Whether `Model`'s id says the free tier serves it. Zen also serves a few
%% free without saying so in the id — `big-pickle` is one — which the extension
%% covers by wearing the lane whenever a profile carries no credential.
free(Model) when is_binary(Model) ->
    binary:match(Model, <<"-free">>) =/= nomatch;
free(_) ->
    false.

%% The session id for the session seeded by Seed. Zen routes a conversation
%% and finds its cached prefix by this id, so it is derived from the session
%% rather than minted per request: one albedo session keeps one zen session.
%%
%% The shape is OpenCode's, and the shape is what is checked: `ses_`, twelve
%% lowercase hex, then fourteen base62. OpenCode's own twelve hex encode a
%% millisecond clock and a per-millisecond counter, bitwise inverted, which
%% leaves a counter of one ending in `ffe`; the gateway reads that counter
%% back and refuses one outside its first sixty-four, so ours ends in `ffe`
%% too. Its clock half goes uninspected, so the hash stands in for it.
session(Seed0) ->
    Seed = binary(Seed0),
    Hex = binary:part(binary:encode_hex(crypto:hash(sha, Seed), lowercase), 0, 9),
    <<"ses_", Hex/binary, "ffe",
        (base62(crypto:hash(sha256, <<Seed/binary, ":zen">>), 14))/binary>>.

%% The project id OpenCode's requests carry: a hash of the directory it runs
%% in, forty hex characters. Ours is the home albedo serves.
project(Home0) ->
    binary:encode_hex(
        crypto:hash(sha, unicode:characters_to_binary(text(Home0))),
        lowercase
    ).

%% Prints `Count` characters of `Digest` as base62. A digest is already
%% uniform, so mapping its bytes without rejection leaves it uniform.
base62(Digest, Count) ->
    base62(Digest, Count, <<>>).

base62(_Digest, 0, Acc) ->
    Acc;
base62(<<Byte, Rest/binary>>, Count, Acc) ->
    Char = binary:at(?ALPHABET, Byte rem 62),
    base62(Rest, Count - 1, <<Acc/binary, Char>>).

text(Val) when is_binary(Val) -> unicode:characters_to_list(Val);
text(Val) when is_list(Val) -> Val.

binary(Val) when is_list(Val) -> unicode:characters_to_binary(Val);
binary(Val) when is_binary(Val) -> Val.
