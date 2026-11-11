%% The Claude model list from the Anthropic Models API, newest first, cached in
%% $ALBEDO_HOME/claude-models.json with each model's limits, image input, and
%% effort levels. A model Anthropic releases reaches the picker without an
%% albedo update.
-module(albedo_claude_models).
-export([read/1, write/2, api_key/1]).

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

%% The Console key of the first claude profile that sets one.
api_key(Home) ->
    case albedo_credentials:config(Home) of
        {ok, #{<<"providers">> := Providers}} when is_map(Providers) ->
            case
                [
                    Key
                 || {_, #{<<"extension">> := <<"claude">>, <<"apiKey">> := <<_, _/binary>> = Key}} <-
                        lists:sort(maps:to_list(Providers))
                ]
            of
                [Key | _] -> {ok, Key};
                [] -> {error, nil}
            end;
        _ ->
            {error, nil}
    end.

path(Home) -> filename:join(text(Home), ?CATALOG).

text(Value) when is_binary(Value) -> unicode:characters_to_list(Value);
text(Value) when is_list(Value) -> Value.
