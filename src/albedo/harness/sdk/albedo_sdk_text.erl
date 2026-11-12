-module(albedo_sdk_text).
-export([from_characters/1, captures/2]).

from_characters(Value) ->
    try unicode:characters_to_binary(Value) of
        Text when is_binary(Text) -> {ok, {some, Text}};
        _ -> {ok, none}
    catch
        _:_ -> {error, nil}
    end.

captures(Text, Pattern) ->
    try re:run(Text, Pattern, [global, {capture, all_but_first, binary}]) of
        nomatch ->
            {ok, []};
        {match, Captures} ->
            case lists:all(fun(Groups) -> lists:all(fun valid_utf8/1, Groups) end, Captures) of
                true -> {ok, Captures};
                false -> {error, nil}
            end;
        _ ->
            {error, nil}
    catch
        _:_ -> {error, nil}
    end.

valid_utf8(Text) ->
    is_binary(unicode:characters_to_binary(Text)).
