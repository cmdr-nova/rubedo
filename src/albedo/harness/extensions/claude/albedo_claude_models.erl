%% The Claude model list from the Anthropic Models API, newest first, cached in
%% $ALBEDO_HOME/claude-models.json with each model's limits, image input, and
%% effort levels. A model Anthropic releases reaches the picker without an
%% albedo update.
-module(albedo_claude_models).
-export([read/1, write/2]).

-define(CATALOG, "claude-models.json").
%% The cache as JSON text for the Gleam decoder.
read(Home) ->
    case file:read_file(path(Home)) of
        {ok, Bytes} -> {ok, Bytes};
        _ -> {error, nil}
    end.

write(Home, Encoded) ->
    case albedo_credentials:write(path(Home), Encoded) of
        ok -> {ok, nil};
        _ -> {error, <<"could not save the Claude model list">>}
    end.

path(Home) -> filename:join(text(Home), ?CATALOG).

text(Value) when is_binary(Value) -> unicode:characters_to_list(Value);
text(Value) when is_list(Value) -> Value.
