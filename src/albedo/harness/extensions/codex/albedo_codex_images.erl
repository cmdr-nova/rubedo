-module(albedo_codex_images).
%% Codex wire transport only; shared imagegen admission owns this socket worker.
-export([post/6]).

-define(MAX_BODY, 8388608).
-define(MAX_REQUEST, 35651584).
-define(TIMEOUT, 600000).

post(Url, Token, Account, Session, Call, Body) when byte_size(Body) =< ?MAX_REQUEST ->
    case destination(Url, Token, Account) of
        {ok, Destination} -> request(Destination, Token, Account, Session, Call, Body);
        Error -> Error
    end;
post(_, _, _, _, _, _) ->
    {error, <<"image generation request exceeds body limit">>}.

%% Validate again at the credential-bearing boundary, independently of settings.
%% Offline fixtures must opt in and use these non-secret synthetic credentials.
destination(<<"https://chatgpt.com/backend-api/codex", Path/binary>>, Token, Account) when
    Path =:= <<"/images/generations">>; Path =:= <<"/images/edits">>
->
    case os:getenv("ALBEDO_TEST_CODEX_IMAGE_ENDPOINT") of
        false ->
            {ok, <<"https://chatgpt.com/backend-api/codex", Path/binary>>};
        Endpoint when
            Token =:= <<"image-fixture-access">>,
            Account =:= <<"image-fixture-account">>
        ->
            fixture_destination(unicode:characters_to_binary(Endpoint), Path);
        _ ->
            {error, <<"image fixture endpoint requires synthetic credentials">>}
    end;
destination(_, _, _) ->
    {error, <<"unsupported Codex image destination">>}.

fixture_destination(Endpoint, Path) ->
    try uri_string:parse(Endpoint) of
        #{scheme := <<"http">>, host := Host} = Uri when
            Host =:= <<"127.0.0.1">>; Host =:= <<"::1">>
        ->
            case
                lists:any(
                    fun(Key) -> maps:is_key(Key, Uri) end,
                    [userinfo, query, fragment]
                )
            of
                false ->
                    Base = string:trim(Endpoint, trailing, "/"),
                    {ok, <<Base/binary, Path/binary>>};
                true ->
                    {error, <<"invalid image fixture endpoint">>}
            end;
        _ ->
            {error, <<"image fixture endpoint must use HTTP numeric loopback">>}
    catch
        _:_ -> {error, <<"invalid image fixture endpoint">>}
    end.

request(Url, Token, Account, Session, Call, Body) ->
    Headers = [
        {<<"authorization">>, <<"Bearer ", Token/binary>>},
        {<<"chatgpt-account-id">>, Account},
        {<<"session_id">>, Session},
        {<<"x-client-request-id">>, Call},
        {<<"x-codex-image-turn-id">>, Call},
        {<<"content-type">>, <<"application/json">>},
        {<<"accept">>, <<"application/json">>}
    ],
    Deadline = erlang:monotonic_time(millisecond) + ?TIMEOUT,
    case albedo_openai_transport:open_once(Url, Headers, Body, 10000) of
        {ok, Connection} ->
            try
                read(Connection, Deadline, 0, <<>>, [], 0)
            after
                albedo_openai_transport:close(Connection)
            end;
        {error, _} ->
            uncertain(<<>>, <<"connection failed">>)
    end.

read(Connection, Deadline, Status, Request, Chunks, Size) ->
    Left = Deadline - erlang:monotonic_time(millisecond),
    case Left > 0 of
        false ->
            uncertain(Request, <<"deadline exceeded">>);
        true ->
            case albedo_openai_transport:receive_message(Connection, Left) of
                {ok, {headers, Code, Headers, Final}} ->
                    Id = header(
                        <<"x-codex-imagegen-request-id">>,
                        Headers,
                        header(<<"x-request-id">>, Headers, <<>>)
                    ),
                    case Final of
                        true -> {ok, {Code, Id, <<>>}};
                        false -> read(Connection, Deadline, Code, Id, [], 0)
                    end;
                {ok, {data, Data, Final}} when Size + byte_size(Data) =< ?MAX_BODY ->
                    Next = [Data | Chunks],
                    case Final of
                        true ->
                            {ok, {Status, Request, iolist_to_binary(lists:reverse(Next))}};
                        false ->
                            read(
                                Connection, Deadline, Status, Request, Next, Size + byte_size(Data)
                            )
                    end;
                {ok, {data, _, _}} ->
                    uncertain(Request, <<"response body exceeds limit">>);
                {error, _} ->
                    uncertain(Request, <<"connection ended before complete response">>)
            end
    end.

header(Name, Headers, Default) ->
    case lists:keyfind(Name, 1, Headers) of
        {_, Value} -> Value;
        false -> Default
    end.

uncertain(Request, Why) ->
    {error,
        <<"Codex image generation ", Why/binary, " (request_id=", Request/binary,
            "); outcome unknown; do not automatically retry">>}.
