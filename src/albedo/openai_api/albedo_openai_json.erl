-module(albedo_openai_json).
-export([
    encode/1,
    replay_item/2,
    prepend_field/3,
    null/0,
    flatten/1,
    data_url/2,
    base64_string/1,
    semantically_empty/1,
    object_fields/1,
    degenerate_python_source/1,
    elide_degenerate_item/1
]).
-export([
    event/1,
    string_field/2,
    optional_string_field/2,
    int_field/2,
    optional_int_field/2,
    int_field_or/3,
    list_field/2,
    object_field/2,
    missing/2,
    empty_except/2,
    string_at/2,
    field_or/4,
    present/3,
    absent/2
]).

encode(Value) -> json:encode(Value).

%% types.ReplayItem with its JSON. The value is decoded back from that JSON:
%% json:decode returns unescaped strings as sub-binaries of its input.
replay_item(Protocol, Value) ->
    Json = iolist_to_binary(json:encode(Value)),
    {replay_item, Protocol, json:decode(Json), Json}.

prepend_field({replay_item, _, _, <<"{", Rest/binary>>}, Key, Value) ->
    [<<"{">>, json:encode(Key), <<":">>, Value, <<",">>, Rest].

null() -> null.

%% Inspect only the container, without decoding or copying its contents.
semantically_empty(null) -> true;
semantically_empty(nil) -> true;
semantically_empty(undefined) -> true;
semantically_empty(<<>>) -> true;
semantically_empty([]) -> true;
semantically_empty({}) -> true;
semantically_empty(Value) when is_map(Value) -> map_size(Value) =:= 0;
semantically_empty(_) -> false.

%% Validate the typed key contract while retaining the original map and values.
object_fields(Value) when is_map(Value) ->
    case has_string_keys(maps:iterator(Value)) of
        true -> {ok, Value};
        false -> {error, #{}}
    end;
object_fields(_) ->
    {error, #{}}.

has_string_keys(Iterator) ->
    case maps:next(Iterator) of
        none -> true;
        {Key, _, Next} when is_binary(Key) -> has_string_keys(Next);
        _ -> false
    end.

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

%% A `data:` URL as a JSON string without concatenating the payload first. The
%% base64 alphabet needs no JSON escaping, so clean data is emitted as is. A
%% stored payload (always clean, see albedo_images.erl) is left as an
%% {albedo_image, Size, Read} placeholder that the transport reads while it
%% writes the body; nothing else may serialize such a body.
data_url(Mime, {stored_data, _, Size, Read}) ->
    [<<"\"data:">>, Mime, <<";base64,">>, {albedo_image, Size, Read}, $"];
data_url(Mime, {inline_data, Data}) ->
    case base64_clean(Data) of
        true -> [<<"\"data:">>, Mime, <<";base64,">>, Data, $"];
        false -> json:encode_binary(<<"data:", Mime/binary, ";base64,", Data/binary>>)
    end.

%% The payload alone as a JSON string, placeholder rules as for data_url/2.
base64_string({stored_data, _, Size, Read}) -> [$", {albedo_image, Size, Read}, $"];
base64_string({inline_data, Data}) -> json:encode_binary(Data).

base64_clean(<<C, Rest/binary>>) when
    (C >= $A andalso C =< $Z);
    (C >= $a andalso C =< $z);
    (C >= $0 andalso C =< $9);
    C =:= $+;
    C =:= $/;
    C =:= $=
->
    base64_clean(Rest);
base64_clean(<<>>) ->
    true;
base64_clean(_) ->
    false.

%% Field reads over objects json:decode produced, whose strings are already
%% valid UTF-8. Each answers {error, nil} for any shape its decode equivalent
%% would not take as is; the caller then runs that decoder for the verdict.

%% An event object and its string `type`.
event(Data) ->
    try json:decode(Data) of
        #{<<"type">> := Kind} = Event when is_binary(Kind) -> {ok, {Kind, Event}};
        _ -> {error, nil}
    catch
        error:_ -> {error, nil}
    end.

string_field(Object, Key) ->
    case Object of
        #{Key := Value} when is_binary(Value) -> {ok, Value};
        _ -> {error, nil}
    end.

%% A field of Kind (string, int, bool, list, or object), or Default when the
%% object has no such key; null is a value of no kind.
field_or(Object, Key, Kind, Default) when is_map(Object) ->
    case Object of
        #{Key := Value} -> kind(Kind, Value);
        _ -> {ok, Default}
    end;
field_or(_, _, _, _) ->
    {error, nil}.

%% A field of Kind as an option: none when the object has no such key.
present(Object, Key, Kind) when is_map(Object) ->
    case Object of
        #{Key := Value} ->
            case kind(Kind, Value) of
                {ok, Typed} -> {ok, {some, Typed}};
                Error -> Error
            end;
        _ ->
            {ok, none}
    end;
present(_, _, _) ->
    {error, nil}.

kind(string, Value) when is_binary(Value) -> {ok, Value};
kind(int, Value) when is_integer(Value) -> {ok, Value};
kind(bool, Value) when is_boolean(Value) -> {ok, Value};
kind(list, Value) when is_list(Value) -> {ok, Value};
kind(object, Value) when is_map(Value) -> {ok, Value};
kind(_, _) -> {error, nil}.

%% Whether Object is an object without Key; null counts as present.
absent(Object, Key) -> is_map(Object) andalso not is_map_key(Key, Object).

%% The string at a path of object keys.
string_at(Value, []) when is_binary(Value) -> {ok, Value};
string_at(Object, [Key | Path]) when is_map(Object) ->
    case Object of
        #{Key := Value} -> string_at(Value, Path);
        _ -> {error, nil}
    end;
string_at(_, _) ->
    {error, nil}.

int_field(Object, Key) ->
    case Object of
        #{Key := Value} when is_integer(Value) -> {ok, Value};
        _ -> {error, nil}
    end.

list_field(Object, Key) ->
    case Object of
        #{Key := Value} when is_list(Value) -> {ok, Value};
        _ -> {error, nil}
    end.

object_field(Object, Key) ->
    case Object of
        #{Key := Value} when is_map(Value) -> {ok, Value};
        _ -> {error, nil}
    end.

%% An absent or null field is none.
optional_string_field(Object, Key) when is_map(Object) ->
    case Object of
        #{Key := null} -> {ok, none};
        #{Key := Value} when is_binary(Value) -> {ok, {some, Value}};
        #{Key := _} -> {error, nil};
        _ -> {ok, none}
    end;
optional_string_field(_, _) ->
    {error, nil}.

optional_int_field(Object, Key) when is_map(Object) ->
    case Object of
        #{Key := null} -> {ok, none};
        #{Key := Value} when is_integer(Value) -> {ok, {some, Value}};
        #{Key := _} -> {error, nil};
        _ -> {ok, none}
    end;
optional_int_field(_, _) ->
    {error, nil}.

%% An absent field is Default; a present one must be an integer.
int_field_or(Object, Key, Default) when is_map(Object) ->
    case Object of
        #{Key := Value} when is_integer(Value) -> {ok, Value};
        #{Key := _} -> {error, nil};
        _ -> {ok, Default}
    end;
int_field_or(_, _, _) ->
    {error, nil}.

missing(Object, Key) ->
    case Object of
        #{Key := null} -> true;
        #{Key := _} -> false;
        _ -> true
    end.

%% Whether every field outside Keys is null or an empty list.
empty_except(Object, Keys) when is_map(Object) ->
    maps:fold(
        fun
            (_, null, Empty) -> Empty;
            (_, [], Empty) -> Empty;
            (Key, _, Empty) -> Empty andalso lists:member(Key, Keys)
        end,
        true,
        Object
    );
empty_except(_, _) ->
    false.

%% Whether a python cell's source shows token-stream corruption: null bytes,
%% repeated-line collapse, or newline-escape prefixes (`\nn`, `u32`, `gpui`).
degenerate_python_source(Code) when is_binary(Code) ->
    case binary:match(Code, <<0>>) of
        {_, _} ->
            true;
        nomatch ->
            Lines = binary:split(Code, <<"\n">>, [global]),
            corrupted_prefixes(Lines, 0) >= 2 orelse
                has_repeated_lines(Lines)
    end;
degenerate_python_source(_) ->
    false.

corrupted_prefixes(_, Count) when Count >= 2 ->
    Count;
corrupted_prefixes([Line | Rest], Count) ->
    Clean = string:trim(Line, trailing, "\r"),
    Next =
        case has_corrupted_prefix(Clean) of
            true -> Count + 1;
            false -> Count
        end,
    corrupted_prefixes(Rest, Next);
corrupted_prefixes([], Count) ->
    Count.

has_corrupted_prefix(Line) ->
    case strip_corrupted_prefix(Line) of
        {ok, <<"  ", Rest/binary>>} ->
            string:trim(Rest, leading, " ") =/= <<>>;
        {ok, Rest} ->
            string:trim(Rest, trailing, " \t") =:= <<"}">>;
        none ->
            false
    end.

strip_corrupted_prefix(<<$n, Rest/binary>>) ->
    {ok, string:trim(Rest, leading, "n")};
strip_corrupted_prefix(<<"u00004e", Rest/binary>>) ->
    {ok, Rest};
strip_corrupted_prefix(<<"u32", Rest/binary>>) ->
    {ok, Rest};
strip_corrupted_prefix(<<"u33", Rest/binary>>) ->
    {ok, Rest};
strip_corrupted_prefix(<<"u4e", Rest/binary>>) ->
    {ok, Rest};
strip_corrupted_prefix(<<"gpui", Rest/binary>>) ->
    {ok, strip_gpui(Rest)};
strip_corrupted_prefix(_) ->
    none.

strip_gpui(<<"gpui", Rest/binary>>) -> strip_gpui(Rest);
strip_gpui(<<"gpu", Rest/binary>>) -> Rest;
strip_gpui(Rest) -> Rest.

has_repeated_lines(Lines) ->
    Kept = [
        normalize_counters(Trimmed)
     || Line <- Lines,
        byte_size(Trimmed = string:trim(Line, both, " \t\r")) > 20,
        binary:first(Trimmed) =/= $#
    ],
    has_repeated_run(Kept) orelse has_repeated_pairs(Kept).

has_repeated_run([A, A, A, A | _]) -> true;
has_repeated_run([_ | Rest]) -> has_repeated_run(Rest);
has_repeated_run([]) -> false.

has_repeated_pairs([A, B, A, B, A, B | _]) -> true;
has_repeated_pairs([_ | Rest]) -> has_repeated_pairs(Rest);
has_repeated_pairs([]) -> false.

normalize_counters(Line) ->
    iolist_to_binary(re:replace(Line, <<"\\b([A-Za-z_]+)[0-9A-F]\\b">>, <<"\\1">>, [global])).

%% Replaces degenerate python cell source inside a ReplayItem with a short
%% marker so corrupted tool-call output does not poison subsequent requests.
elide_degenerate_item({replay_item, Protocol, Value, _Json} = Item) when is_map(Value) ->
    case elide_replay_value(Protocol, Value) of
        unchanged -> Item;
        {elided, Updated} -> replay_item(Protocol, Updated)
    end;
elide_degenerate_item(Item) ->
    Item.

%% `python` is the kernel's cell tool, albedo/harness/kernel/tool.name.
elide_replay_value(
    responses,
    #{
        <<"type">> := <<"function_call">>,
        <<"name">> := <<"python">>,
        <<"arguments">> := Args
    } = Value
) when is_binary(Args) ->
    case elide_python_arguments(Args) of
        unchanged -> unchanged;
        {elided, NewArgs} -> {elided, Value#{<<"arguments">> => NewArgs}}
    end;
elide_replay_value(chat_completions, #{<<"tool_calls">> := Calls} = Value) when is_list(Calls) ->
    case elide_chat_calls(Calls, false, []) of
        unchanged ->
            unchanged;
        {elided, NewCalls} ->
            Updated = Value#{<<"tool_calls">> => NewCalls},
            {elided, elide_converse_details(Updated)}
    end;
elide_replay_value(_, _) ->
    unchanged.

elide_chat_calls(
    [
        #{
            <<"function">> := #{
                <<"name">> := <<"python">>,
                <<"arguments">> := Args
            } = Fn
        } = Call
        | Rest
    ],
    Changed,
    Acc
) when is_binary(Args) ->
    case elide_python_arguments(Args) of
        unchanged ->
            elide_chat_calls(Rest, Changed, [Call | Acc]);
        {elided, NewArgs} ->
            elide_chat_calls(Rest, true, [
                Call#{<<"function">> => Fn#{<<"arguments">> => NewArgs}} | Acc
            ])
    end;
elide_chat_calls([Call | Rest], Changed, Acc) ->
    elide_chat_calls(Rest, Changed, [Call | Acc]);
elide_chat_calls([], true, Acc) ->
    {elided, lists:reverse(Acc)};
elide_chat_calls([], false, _) ->
    unchanged.

elide_converse_details(#{<<"reasoning_details">> := Details} = Value) when is_list(Details) ->
    Value#{<<"reasoning_details">> => [elide_converse_detail(D) || D <- Details]};
elide_converse_details(Value) ->
    Value.

elide_converse_detail(#{<<"type">> := <<"bedrock_converse">>, <<"blocks">> := Blocks} = Detail) when
    is_list(Blocks)
->
    Detail#{<<"blocks">> => [elide_converse_block(B) || B <- Blocks]};
elide_converse_detail(Detail) ->
    Detail.

elide_converse_block(
    #{
        <<"toolUse">> := #{
            <<"name">> := <<"python">>,
            <<"input">> := #{<<"code">> := Code} = Input
        } = ToolUse
    } = Block
) when
    is_binary(Code)
->
    case degenerate_python_source(Code) of
        true ->
            Block#{
                <<"toolUse">> => ToolUse#{<<"input">> => Input#{<<"code">> => elided_code(Code)}}
            };
        false ->
            Block
    end;
elide_converse_block(Block) ->
    Block.

elide_python_arguments(Args) ->
    try json:decode(Args) of
        #{<<"code">> := Code} = Map when is_binary(Code) ->
            case degenerate_python_source(Code) of
                true ->
                    {elided, iolist_to_binary(json:encode(Map#{<<"code">> => elided_code(Code)}))};
                false ->
                    unchanged
            end;
        _ ->
            unchanged
    catch
        _:_ -> unchanged
    end.

elided_code(Code) ->
    Note =
        <<"# [cell source elided: contained degenerate token/newline corruption; rely on the tool result]">>,
    case first_comment_line(binary:split(Code, <<"\n">>, [global])) of
        <<>> -> Note;
        Comment -> <<Comment/binary, "\n", Note/binary>>
    end.

first_comment_line([Line | Rest]) ->
    case string:trim(Line, both, " \t\r") of
        <<>> ->
            first_comment_line(Rest);
        <<$#, _/binary>> = Comment ->
            case binary:match(Comment, <<0>>) of
                nomatch -> binary:part(Comment, 0, min(byte_size(Comment), 200));
                _ -> <<>>
            end;
        _ ->
            <<>>
    end;
first_comment_line([]) ->
    <<>>.
