-module(albedo_mistral).
%% Mistral's browser device sign-in.
%% Credential selection and model discovery policy live in typed Gleam.

-export([
    device_start/0, device_start/1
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

%% ---- text ---------------------------------------------------------------

text(Value) when is_binary(Value) -> unicode:characters_to_list(Value);
text(Value) -> Value.

binary(Value) when is_binary(Value) -> Value;
binary(Value) -> unicode:characters_to_binary(text(Value)).
