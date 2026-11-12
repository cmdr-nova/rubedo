-module(albedo_mistral).
%% Mistral's browser device sign-in and native stream/replay transformations.
%% Credential selection and model discovery policy live in typed Gleam.

-export([
    device_start/0, device_start/1,
    chunk/1,
    replay/2,
    tool_id/1
]).

-define(CONSOLE_URL, <<"https://console.mistral.ai">>).
-define(POLL_MS, 3000).
-define(SIGN_IN_MS, 600000).

%% ---- browser sign-in ----------------------------------------------------

%% Mistral Vibe's sign-in: start a process on the console with a PKCE
%% challenge, wait while the person signs in, then trade the exchange token
%% and verifier for an API key. The key never expires, so it is saved as a
%% key account like a pasted one.
device_start() ->
    device_start(?CONSOLE_URL).

device_start(Console0) ->
    Console = string:trim(binary(Console0), trailing, "/"),
    Api = <<Console/binary, "/api">>,
    Verifier = base64url(crypto:strong_rand_bytes(64)),
    Challenge = base64url(crypto:hash(sha256, Verifier)),
    Body = json:encode(#{
        <<"code_challenge">> => Challenge, <<"code_challenge_method">> => <<"S256">>
    }),
    case post_json(<<Api/binary, "/vibe/sign-in">>, Body) of
        {ok, 200, Response} ->
            case decode(Response) of
                #{
                    <<"process_id">> := <<_, _/binary>> = Process,
                    <<"sign_in_url">> := <<_, _/binary>> = SignIn,
                    <<"poll_url">> := <<_, _/binary>> = Poll
                } = Started ->
                    case under(SignIn, Console) andalso under(Poll, Api) of
                        true ->
                            Deadline = deadline(maps:get(<<"expires_at">>, Started, <<>>)),
                            Complete = fun(Progress) ->
                                case poll(Poll, Deadline, Progress, 0) of
                                    {ok, Token} -> exchange(Api, Process, Token, Verifier);
                                    Error -> Error
                                end
                            end,
                            {ok,
                                {SignIn, <<"Sign in with your Mistral account and return here.">>,
                                    Complete}};
                        false ->
                            {error, <<"Mistral sign-in returned an unexpected URL.">>}
                    end;
                _ ->
                    {error, <<"Mistral sign-in returned an incomplete response.">>}
            end;
        {ok, Status, Response} ->
            {error, albedo_http:failure(<<"Mistral sign-in">>, Status, Response)};
        {error, Reason} ->
            {error, Reason}
    end.

%% A URL the console hands back must stay on the console's origin, at or
%% under `Base`'s path.
under(Url, Base) ->
    case {uri_string:parse(Url), uri_string:parse(Base)} of
        {
            #{scheme := Scheme, host := Host, path := Path} = U,
            #{scheme := Scheme, host := Host} = B
        } ->
            Root = maps:get(path, B, <<>>),
            maps:get(port, U, none) =:= maps:get(port, B, none) andalso
                (Path =:= Root orelse string:prefix(Path, <<Root/binary, "/">>) =/= nomatch);
        _ ->
            false
    end.

deadline(ExpiresAt) ->
    Now = erlang:system_time(millisecond),
    try calendar:rfc3339_to_system_time(text(ExpiresAt), [{unit, millisecond}]) of
        At when At > Now -> At;
        _ -> Now + ?SIGN_IN_MS
    catch
        _:_ -> Now + ?SIGN_IN_MS
    end.

%% Like Mistral Vibe, a status check may fail three times in a row before the
%% sign-in gives up.
poll(Url, Deadline, Progress, Failures) ->
    case erlang:system_time(millisecond) >= Deadline of
        true ->
            {error, <<"Mistral sign-in expired.">>};
        false ->
            Progress(<<"Waiting for sign-in in your browser…"/utf8>>),
            receive
                {input, _} -> ok
            after ?POLL_MS -> ok
            end,
            case
                albedo_http:fetch(
                    get, Url, [{"accept", "application/json"}, {"user-agent", "albedo"}], none
                )
            of
                {ok, 410, _} ->
                    {error, <<"Mistral sign-in expired.">>};
                {ok, 200, Response} ->
                    case decode(Response) of
                        #{<<"status">> := <<"pending">>} ->
                            poll(Url, Deadline, Progress, 0);
                        #{
                            <<"status">> := <<"completed">>,
                            <<"exchange_token">> := <<_, _/binary>> = Token
                        } ->
                            {ok, Token};
                        #{<<"status">> := <<"expired">>} ->
                            {error, <<"Mistral sign-in expired.">>};
                        #{<<"status">> := <<"denied">>} ->
                            {error, <<"Mistral sign-in was denied.">>};
                        #{<<"status">> := <<"error">>} = Failed ->
                            {error,
                                case maps:get(<<"message">>, Failed, <<>>) of
                                    <<_, _/binary>> = Message ->
                                        <<"Mistral sign-in failed: ", Message/binary>>;
                                    _ ->
                                        <<"Mistral sign-in failed.">>
                                end};
                        _ ->
                            {error, <<"Mistral sign-in returned an unknown state.">>}
                    end;
                {ok, _, _} when Failures < 2 -> poll(Url, Deadline, Progress, Failures + 1);
                {error, _} when Failures < 2 -> poll(Url, Deadline, Progress, Failures + 1);
                {ok, Status, Response} ->
                    {error, albedo_http:failure(<<"Mistral sign-in status">>, Status, Response)};
                {error, Reason} ->
                    {error, Reason}
            end
    end.

exchange(Api, Process, Token, Verifier) ->
    Body = json:encode(#{<<"exchange_token">> => Token, <<"code_verifier">> => Verifier}),
    case post_json(<<Api/binary, "/vibe/sign-in/", Process/binary, "/exchange">>, Body) of
        {ok, 200, Response} ->
            case decode(Response) of
                #{<<"api_key">> := <<_, _/binary>> = Key} ->
                    %% No endpoint of its own: the profile's base url applies.
                    {ok, #{
                        <<"type">> => <<"key">>,
                        <<"apiKey">> => Key,
                        <<"endpoint">> => <<>>,
                        <<"label">> =>
                            <<"Mistral sign-in ", (albedo_key_accounts:label(Key))/binary>>
                    }};
                _ ->
                    {error, <<"Mistral sign-in returned no API key.">>}
            end;
        {ok, Status, Response} ->
            {error, albedo_http:failure(<<"Mistral sign-in exchange">>, Status, Response)};
        {error, Reason} ->
            {error, Reason}
    end.

post_json(Url, Body) ->
    albedo_http:fetch(
        post,
        Url,
        [{"accept", "application/json"}, {"user-agent", "albedo"}],
        {"application/json", Body}
    ).

decode(Body) ->
    try
        json:decode(iolist_to_binary(Body))
    catch
        _:_ -> invalid
    end.

base64url(Bytes) ->
    base64:encode(Bytes, #{mode => urlsafe, padding => false}).

%% ---- wire ---------------------------------------------------------------

%% One streamed chunk in the shape the shared reducer reads: a thinking
%% model's `delta.content` is a list of `thinking` and `text` chunks, which
%% become `reasoning_content` and `content`, and the delta keeps only the
%% fields the reducer reads (Mistral's carries `index`, `tool_call_id` and
%% `metadata` too). A chunk that needs neither passes unchanged.
chunk(Data) ->
    case decode(Data) of
        #{<<"choices">> := Choices} = Chunk when is_list(Choices) ->
            case [choice(C) || C <- Choices] of
                Choices -> Data;
                Read -> iolist_to_binary(json:encode(Chunk#{<<"choices">> => Read}))
            end;
        _ ->
            Data
    end.

-define(DELTA_FIELDS, [<<"role">>, <<"content">>, <<"tool_calls">>, <<"reasoning_content">>]).

choice(#{<<"delta">> := Delta} = Choice) when is_map(Delta) ->
    Choice#{<<"delta">> => content(maps:with(?DELTA_FIELDS, Delta))};
choice(Choice) ->
    Choice.

content(#{<<"content">> := Parts} = Delta) when is_list(Parts) ->
    Thinking = iolist_to_binary([thinking_text(P) || #{<<"type">> := <<"thinking">>} = P <- Parts]),
    Text = iolist_to_binary([
        T
     || #{<<"type">> := <<"text">>, <<"text">> := T} <- Parts, is_binary(T)
    ]),
    Content = maps:remove(<<"content">>, Delta),
    WithText =
        case Text of
            <<>> -> Content;
            _ -> Content#{<<"content">> => Text}
        end,
    case Thinking of
        <<>> -> WithText;
        _ -> WithText#{<<"reasoning_content">> => Thinking}
    end;
content(Delta) ->
    Delta.

thinking_text(#{<<"thinking">> := Inner}) when is_list(Inner) ->
    [
        case I of
            #{<<"text">> := T} when is_binary(T) -> T;
            T when is_binary(T) -> T;
            _ -> <<>>
        end
     || I <- Inner
    ];
thinking_text(_) ->
    <<>>.

%% A replayed chat assistant message as Mistral takes it back. Mistral refuses
%% fields it does not document, so only `role`, `content` and `tool_calls`
%% remain; reasoning goes back as a `thinking` chunk ahead of the text when
%% `Thinking` is true and is dropped otherwise, and every tool call id becomes
%% Mistral's shape. A message left with neither content nor tool calls, which
%% Mistral refuses, answers an empty binary so the caller drops it.
replay(Json, Thinking) ->
    Message = json:decode(iolist_to_binary(Json)),
    Text =
        case maps:get(<<"content">>, Message, null) of
            T when is_binary(T) -> T;
            _ -> <<>>
        end,
    Reasoning =
        case Thinking of
            true ->
                first_text([
                    maps:get(<<"reasoning_content">>, Message, <<>>),
                    maps:get(<<"reasoning">>, Message, <<>>)
                ]);
            false ->
                <<>>
        end,
    Content =
        case {Reasoning, Text} of
            {<<>>, <<>>} ->
                null;
            {<<>>, _} ->
                Text;
            _ ->
                Think = #{
                    <<"type">> => <<"thinking">>,
                    <<"thinking">> => [#{<<"type">> => <<"text">>, <<"text">> => Reasoning}]
                },
                [Think | [#{<<"type">> => <<"text">>, <<"text">> => Text} || Text =/= <<>>]]
        end,
    Calls =
        case maps:get(<<"tool_calls">>, Message, null) of
            List when is_list(List) -> lists:filtermap(fun call/1, List);
            _ -> []
        end,
    Base = #{<<"role">> => <<"assistant">>, <<"content">> => Content},
    case {Content, Calls} of
        {null, []} -> <<>>;
        {_, []} -> iolist_to_binary(json:encode(Base));
        _ -> iolist_to_binary(json:encode(Base#{<<"tool_calls">> => Calls}))
    end.

first_text([<<_, _/binary>> = T | _]) -> T;
first_text([_ | Rest]) -> first_text(Rest);
first_text([]) -> <<>>.

%% A call without an id or a name cannot be paired with a result; it is
%% dropped rather than failing the request.
call(#{
    <<"id">> := <<_, _/binary>> = Id,
    <<"function">> := #{<<"name">> := <<_, _/binary>> = Name} = Function
}) ->
    {true, #{
        <<"id">> => tool_id(Id),
        <<"type">> => <<"function">>,
        <<"function">> => #{
            <<"name">> => Name,
            <<"arguments">> => maps:get(<<"arguments">>, Function, <<"{}">>)
        }
    }};
call(_) ->
    false.

%% Mistral takes tool call ids of exactly nine letters and digits. Its own
%% ids already are; any other provider's id maps to the same nine every time,
%% so a call and its result still match.
tool_id(Id0) ->
    Id = binary(Id0),
    case byte_size(Id) =:= 9 andalso alphanumeric(Id) of
        true -> Id;
        false -> binary:part(binary:encode_hex(crypto:hash(sha256, Id), lowercase), 0, 9)
    end.

alphanumeric(Id) ->
    lists:all(
        fun(C) ->
            (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z) orelse
                (C >= $0 andalso C =< $9)
        end,
        binary_to_list(Id)
    ).

%% ---- text ---------------------------------------------------------------

text(Value) when is_binary(Value) -> unicode:characters_to_list(Value);
text(Value) -> Value.

binary(Value) when is_binary(Value) -> Value;
binary(Value) -> unicode:characters_to_binary(text(Value)).
