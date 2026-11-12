-module(albedo_mistral).
%% Mistral's browser sign-in: the requests, the expiry deadline and the status
%% poll. sign_in.gleam builds the request bodies, the PKCE pair, the URL check
%% and the stored credential.

-export([start/2]).

-define(POLL_MS, 3000).
-define(SIGN_IN_MS, 600000).

%% The argument is sign_in.gleam's Native record, field for field:
%%
%%   console        the console's base url, no trailing slash
%%   api            the console's API root
%%   start_body     JSON body that starts the sign-in
%%   valid          fun(SignInUrl, PollUrl) -> boolean()
%%   exchange_body  fun(ExchangeToken) -> JSON body of the exchange
%%   credential     fun(ApiKey) -> map() to store
start({native, _Console, Api, StartBody, Valid, ExchangeBody, Credential}, Now) ->
    case post_json(<<Api/binary, "/vibe/sign-in">>, StartBody) of
        {ok, 200, Response} ->
            case decode(Response) of
                #{
                    <<"process_id">> := <<_, _/binary>> = Process,
                    <<"sign_in_url">> := <<_, _/binary>> = SignIn,
                    <<"poll_url">> := <<_, _/binary>> = Poll
                } = Started ->
                    case Valid(SignIn, Poll) of
                        true ->
                            Deadline = deadline(maps:get(<<"expires_at">>, Started, <<>>), Now()),
                            Complete = fun(Progress) ->
                                case poll(Poll, Deadline, Progress, 0, Now) of
                                    {ok, Token} ->
                                        exchange(Api, Process, ExchangeBody(Token), Credential);
                                    Error ->
                                        Error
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

deadline(ExpiresAt, Now) ->
    try calendar:rfc3339_to_system_time(text(ExpiresAt), [{unit, millisecond}]) of
        At when At > Now -> At;
        _ -> Now + ?SIGN_IN_MS
    catch
        _:_ -> Now + ?SIGN_IN_MS
    end.

%% Like Mistral Vibe, a status check may fail three times in a row before the
%% sign-in gives up.
poll(Url, Deadline, Progress, Failures, Now) ->
    case Now() >= Deadline of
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
                            poll(Url, Deadline, Progress, 0, Now);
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
                {ok, _, _} when Failures < 2 -> poll(Url, Deadline, Progress, Failures + 1, Now);
                {error, _} when Failures < 2 -> poll(Url, Deadline, Progress, Failures + 1, Now);
                {ok, Status, Response} ->
                    {error, albedo_http:failure(<<"Mistral sign-in status">>, Status, Response)};
                {error, Reason} ->
                    {error, Reason}
            end
    end.

exchange(Api, Process, Body, Credential) ->
    case post_json(<<Api/binary, "/vibe/sign-in/", Process/binary, "/exchange">>, Body) of
        {ok, 200, Response} ->
            case decode(Response) of
                #{<<"api_key">> := <<_, _/binary>> = Key} ->
                    {ok, Credential(Key)};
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

%% ---- text ---------------------------------------------------------------

text(Value) when is_binary(Value) -> unicode:characters_to_list(Value);
text(Value) -> Value.
