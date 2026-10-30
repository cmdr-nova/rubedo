-module(albedo_mistral).
%% Mistral provider: its API key, the browser sign-in Mistral Vibe uses to mint
%% one, the chat models the API lists, and the two places Mistral's Chat
%% Completions differs from the shared reducer and replay shape: thinking
%% arrives and goes back as typed content chunks, and tool call ids are nine
%% letters and digits.
%%
%% A key is a key account in creds.json's `accounts.mistral` (what /login, the
%% browser sign-in and PUT /auth/keys save), a profile's own `apiKey`, or
%% MISTRAL_API_KEY in the daemon's environment.

-export([access/3, label/3, limited/4, models/2, serves/2, default_base_url/0,
         device_start/0, device_start/1, account/1,
         chunk/1, replay/2, tool_id/1]).

-define(STORE, <<"mistral">>).
-define(DEFAULT_BASE_URL, <<"https://api.mistral.ai/v1">>).
-define(CONSOLE_URL, <<"https://console.mistral.ai">>).
-define(FETCH_TIMEOUT_MS, 10000).
-define(CONNECT_TIMEOUT_MS, 5000).
-define(LISTED_TTL_MS, 300000).
-define(FAILED_TTL_MS, 60000).
-define(CACHE, {?MODULE, models}).
-define(POLL_MS, 3000).
-define(SIGN_IN_MS, 600000).

default_base_url() ->
    ?DEFAULT_BASE_URL.

%% ---- credentials --------------------------------------------------------

%% The session's endpoint and key. A profile with its own key, a pinned account
%% or an explicit rotation uses exactly those; otherwise the selected saved
%% account, then the first, then MISTRAL_API_KEY.
access(Home0, Profile0, Session0) ->
    Home = text(Home0),
    Profile = binary(Profile0),
    Session = binary(Session0),
    case candidates(Home, Profile) of
        {ok, [_ | _] = Values} ->
            [First | _] = albedo_accounts:order(?STORE, Values, Session,
                fun albedo_key_accounts:identity/1),
            albedo_accounts:remember(?STORE, Session, albedo_key_accounts:identity(First)),
            {ok, {endpoint(Home, Profile, First), maps:get(<<"apiKey">>, First)}};
        {ok, []} ->
            {error, <<"Mistral is not authenticated; run /login to sign in or add a Mistral API key, or set MISTRAL_API_KEY">>};
        Error ->
            Error
    end.

candidates(Home, Profile) ->
    Settings = profile_settings(Home, Profile),
    Bound = maps:get(<<"apiKey">>, Settings, <<>>) =/= <<>>
        orelse maps:get(<<"accountId">>, Settings, null) =/= null
        orelse maps:get(<<"accountIds">>, Settings, null) =/= null,
    case Bound of
        true -> albedo_key_accounts:resolve(Home, ?STORE, Profile);
        false ->
            Now = erlang:system_time(millisecond),
            Ordered = selected(saved(Home)) ++ env_accounts(Home, Settings),
            Free = [V || V <- Ordered, not albedo_accounts:limited(V, Now)],
            {ok, lists:sublist(Free ++ Ordered, 1)}
    end.

saved(Home) ->
    case albedo_credentials:accounts(albedo_credentials:creds_path(Home)) of
        {ok, Data} ->
            [V || #{<<"type">> := <<"key">>, <<"apiKey">> := <<_, _/binary>>} = V
                      <- albedo_credentials:values(Data, ?STORE)];
        _ -> []
    end.

selected(Values) ->
    case [V || V <- Values, maps:get(<<"selected">>, V, false) =:= true] of
        [] -> Values;
        Chosen -> Chosen
    end.

env_accounts(Home, Settings) ->
    albedo_key_accounts:env(Home, ?STORE, maps:get(<<"baseUrl">>, Settings, <<>>)).

%% The account's own endpoint, then the profile's, then MISTRAL_BASE_URL.
endpoint(_Home, _Profile, #{<<"endpoint">> := <<_, _/binary>> = Endpoint}) ->
    base_url(Endpoint);
endpoint(Home, Profile, _Account) ->
    Env = case os:getenv("MISTRAL_BASE_URL") of
        Value when is_list(Value) -> unicode:characters_to_binary(Value);
        false -> <<>>
    end,
    case maps:get(<<"baseUrl">>, profile_settings(Home, Profile), <<>>) of
        <<>> -> base_url(Env);
        Url -> base_url(Url)
    end.

base_url(Url) ->
    case string:trim(binary(Url), both, " /") of
        <<>> -> ?DEFAULT_BASE_URL;
        Trimmed -> Trimmed
    end.

%% Whether `Endpoint` is Mistral's API or the base url a Mistral profile names.
serves(Home0, Endpoint0) ->
    Endpoint = base_url(Endpoint0),
    Endpoint =:= ?DEFAULT_BASE_URL orelse
        case albedo_credentials:config(text(Home0)) of
            {ok, #{<<"providers">> := Providers}} when is_map(Providers) ->
                lists:any(fun(Profile) ->
                    is_map(Profile)
                        andalso maps:get(<<"extension">>, Profile, <<>>) =:= ?STORE
                        andalso base_url(maps:get(<<"baseUrl">>, Profile, <<>>)) =:= Endpoint
                end, maps:values(Providers));
            _ -> false
        end.

profile_settings(Home, Profile) ->
    case albedo_credentials:config(Home) of
        {ok, #{<<"providers">> := #{Profile := Saved}}} when is_map(Saved) -> Saved;
        _ -> #{}
    end.

%% ---- limits -------------------------------------------------------------

%% Records the limit a 429 reports against the key that met it, and names the
%% account the next turn would use.
limited(Home0, Profile0, Key0, Lasting) ->
    Home = text(Home0),
    Profile = binary(Profile0),
    case matching(Home, Profile, binary(Key0)) of
        [Account | _] -> albedo_key_accounts:limited(Home, ?STORE, Profile, Account, Lasting);
        [] -> {error, <<"The key account is no longer available">>}
    end.

%% The label of the account that served, without ever naming the key.
label(Home0, Profile0, Key0) ->
    Key = binary(Key0),
    case matching(text(Home0), binary(Profile0), Key) of
        [Account | _] -> maps:get(<<"label">>, Account, albedo_key_accounts:label(Key));
        [] -> albedo_key_accounts:label(Key)
    end.

matching(Home, Profile, Key) ->
    case candidates(Home, Profile) of
        {ok, Values} -> [V || V <- Values ++ saved(Home), maps:get(<<"apiKey">>, V) =:= Key];
        _ -> []
    end.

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
    Body = json:encode(#{<<"code_challenge">> => Challenge, <<"code_challenge_method">> => <<"S256">>}),
    case post_json(<<Api/binary, "/vibe/sign-in">>, Body) of
        {ok, 200, Response} ->
            case decode(Response) of
                #{<<"process_id">> := <<_, _/binary>> = Process,
                  <<"sign_in_url">> := <<_, _/binary>> = SignIn,
                  <<"poll_url">> := <<_, _/binary>> = Poll} = Started ->
                    case under(SignIn, Console) andalso under(Poll, Api) of
                        true ->
                            Deadline = deadline(maps:get(<<"expires_at">>, Started, <<>>)),
                            Complete = fun(Progress) ->
                                case poll(Poll, Deadline, Progress, 0) of
                                    {ok, Token} -> exchange(Api, Process, Token, Verifier);
                                    Error -> Error
                                end
                            end,
                            {ok, {SignIn, <<"Sign in with your Mistral account and return here.">>, Complete}};
                        false ->
                            {error, <<"Mistral sign-in returned an unexpected URL.">>}
                    end;
                _ -> {error, <<"Mistral sign-in returned an incomplete response.">>}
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
        {#{scheme := Scheme, host := Host, path := Path} = U, #{scheme := Scheme, host := Host} = B} ->
            Root = maps:get(path, B, <<>>),
            maps:get(port, U, none) =:= maps:get(port, B, none)
                andalso (Path =:= Root orelse string:prefix(Path, <<Root/binary, "/">>) =/= nomatch);
        _ -> false
    end.

deadline(ExpiresAt) ->
    Now = erlang:system_time(millisecond),
    try calendar:rfc3339_to_system_time(text(ExpiresAt), [{unit, millisecond}]) of
        At when At > Now -> At;
        _ -> Now + ?SIGN_IN_MS
    catch _:_ -> Now + ?SIGN_IN_MS
    end.

%% Like Mistral Vibe, a status check may fail three times in a row before the
%% sign-in gives up.
poll(Url, Deadline, Progress, Failures) ->
    case erlang:system_time(millisecond) >= Deadline of
        true -> {error, <<"Mistral sign-in expired.">>};
        false ->
            Progress(<<"Waiting for sign-in in your browser…"/utf8>>),
            receive {input, _} -> ok after ?POLL_MS -> ok end,
            case albedo_http:fetch(get, Url, [{"accept", "application/json"}, {"user-agent", "albedo"}], none) of
                {ok, 410, _} -> {error, <<"Mistral sign-in expired.">>};
                {ok, 200, Response} ->
                    case decode(Response) of
                        #{<<"status">> := <<"pending">>} -> poll(Url, Deadline, Progress, 0);
                        #{<<"status">> := <<"completed">>, <<"exchange_token">> := <<_, _/binary>> = Token} -> {ok, Token};
                        #{<<"status">> := <<"expired">>} -> {error, <<"Mistral sign-in expired.">>};
                        #{<<"status">> := <<"denied">>} -> {error, <<"Mistral sign-in was denied.">>};
                        #{<<"status">> := <<"error">>} = Failed ->
                            {error, case maps:get(<<"message">>, Failed, <<>>) of
                                <<_, _/binary>> = Message -> <<"Mistral sign-in failed: ", Message/binary>>;
                                _ -> <<"Mistral sign-in failed.">>
                            end};
                        _ -> {error, <<"Mistral sign-in returned an unknown state.">>}
                    end;
                {ok, _, _} when Failures < 2 -> poll(Url, Deadline, Progress, Failures + 1);
                {error, _} when Failures < 2 -> poll(Url, Deadline, Progress, Failures + 1);
                {ok, Status, Response} ->
                    {error, albedo_http:failure(<<"Mistral sign-in status">>, Status, Response)};
                {error, Reason} -> {error, Reason}
            end
    end.

exchange(Api, Process, Token, Verifier) ->
    Body = json:encode(#{<<"exchange_token">> => Token, <<"code_verifier">> => Verifier}),
    case post_json(<<Api/binary, "/vibe/sign-in/", Process/binary, "/exchange">>, Body) of
        {ok, 200, Response} ->
            case decode(Response) of
                #{<<"api_key">> := <<_, _/binary>> = Key} ->
                    %% No endpoint of its own: the profile's base url applies.
                    {ok, #{<<"type">> => <<"key">>, <<"apiKey">> => Key, <<"endpoint">> => <<>>,
                           <<"label">> => <<"Mistral sign-in ", (albedo_key_accounts:label(Key))/binary>>}};
                _ -> {error, <<"Mistral sign-in returned no API key.">>}
            end;
        {ok, Status, Response} ->
            {error, albedo_http:failure(<<"Mistral sign-in exchange">>, Status, Response)};
        {error, Reason} -> {error, Reason}
    end.

%% How /login names a saved Mistral account.
account(#{<<"apiKey">> := <<_, _/binary>> = Key} = Credential) ->
    Label = case maps:get(<<"label">>, Credential, <<>>) of
        <<_, _/binary>> = Named -> Named;
        _ -> albedo_key_accounts:label(Key)
    end,
    Selected = maps:get(<<"selected">>, Credential, false) =:= true,
    Detail = case Selected of
        true -> <<"mistral api key · selected"/utf8>>;
        false -> <<"mistral api key">>
    end,
    {account, albedo_key_accounts:label(Key), Label, Detail, Selected};
account(_) ->
    {account, <<>>, <<"invalid Mistral account">>, <<>>, false}.

post_json(Url, Body) ->
    albedo_http:fetch(post, Url, [{"accept", "application/json"}, {"user-agent", "albedo"}],
                      {"application/json", Body}).

decode(Body) ->
    try json:decode(iolist_to_binary(Body)) catch _:_ -> invalid end.

base64url(Bytes) ->
    base64:encode(Bytes, #{mode => urlsafe, padding => false}).

%% ---- models -------------------------------------------------------------

%% The chat models with tool calling the endpoint lists for the first key
%% albedo can see, remembered per endpoint for a while so the picker does not
%% ask once per row; a changed key is asked at once.
models(Home0, Endpoint0) ->
    Endpoint = base_url(Endpoint0),
    Home = text(Home0),
    case [maps:get(<<"apiKey">>, V) || V <- selected(saved(Home)) ++ env_accounts(Home, #{})] of
        [Key | _] -> remembered(Endpoint, Key);
        [] -> {error, <<"no Mistral API key">>}
    end.

remembered(Endpoint, Key) ->
    Now = erlang:monotonic_time(millisecond),
    Cache = try persistent_term:get(?CACHE) catch error:badarg -> #{} end,
    Fingerprint = erlang:phash2(Key),
    case maps:get(Endpoint, Cache, none) of
        {Until, Fingerprint, Result} when Until > Now -> Result;
        _ ->
            Result = fetch(Endpoint, Key),
            Ttl = case Result of {ok, _} -> ?LISTED_TTL_MS; _ -> ?FAILED_TTL_MS end,
            Kept = maps:filter(fun(_, {Until, _, _}) -> Until > Now end, Cache),
            persistent_term:put(?CACHE, Kept#{Endpoint => {Now + Ttl, Fingerprint, Result}}),
            Result
    end.

fetch(Endpoint, Key) ->
    Headers = [{"authorization", ["Bearer ", Key]}, {"accept", "application/json"},
               {"user-agent", "albedo"}],
    case albedo_http:get(<<Endpoint/binary, "/models">>, Headers, ?FETCH_TIMEOUT_MS, ?CONNECT_TIMEOUT_MS) of
        {ok, {200, _, Body}} -> chat_models(Body);
        {ok, {401, _, _}} -> {error, <<"Mistral refused the API key">>};
        {ok, {Status, _, _}} ->
            {error, iolist_to_binary(io_lib:format("endpoint returned HTTP ~B", [Status]))};
        {error, Reason} ->
            {error, iolist_to_binary(io_lib:format("could not reach endpoint: ~p", [Reason]))}
    end.

%% Only models that chat and call tools can run a session; the list also
%% carries embedding, OCR, moderation and audio models.
chat_models(Body) ->
    case decode(Body) of
        #{<<"data">> := List} when is_list(List) ->
            case lists:usort([Id || #{<<"id">> := <<_, _/binary>> = Id,
                                      <<"capabilities">> := #{<<"completion_chat">> := true,
                                                              <<"function_calling">> := true}} <- List]) of
                [] -> {error, <<"endpoint listed no chat models">>};
                Ids -> {ok, Ids}
            end;
        _ -> {error, <<"unexpected /models response shape">>}
    end.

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
        _ -> Data
    end.

-define(DELTA_FIELDS, [<<"role">>, <<"content">>, <<"tool_calls">>, <<"reasoning_content">>]).

choice(#{<<"delta">> := Delta} = Choice) when is_map(Delta) ->
    Choice#{<<"delta">> => content(maps:with(?DELTA_FIELDS, Delta))};
choice(Choice) ->
    Choice.

content(#{<<"content">> := Parts} = Delta) when is_list(Parts) ->
    Thinking = iolist_to_binary([thinking_text(P) || #{<<"type">> := <<"thinking">>} = P <- Parts]),
    Text = iolist_to_binary([T || #{<<"type">> := <<"text">>, <<"text">> := T} <- Parts, is_binary(T)]),
    Content = maps:remove(<<"content">>, Delta),
    WithText = case Text of <<>> -> Content; _ -> Content#{<<"content">> => Text} end,
    case Thinking of <<>> -> WithText; _ -> WithText#{<<"reasoning_content">> => Thinking} end;
content(Delta) ->
    Delta.

thinking_text(#{<<"thinking">> := Inner}) when is_list(Inner) ->
    [case I of
         #{<<"text">> := T} when is_binary(T) -> T;
         T when is_binary(T) -> T;
         _ -> <<>>
     end || I <- Inner];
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
    Text = case maps:get(<<"content">>, Message, null) of
        T when is_binary(T) -> T;
        _ -> <<>>
    end,
    Reasoning = case Thinking of
        true -> first_text([maps:get(<<"reasoning_content">>, Message, <<>>),
                            maps:get(<<"reasoning">>, Message, <<>>)]);
        false -> <<>>
    end,
    Content = case {Reasoning, Text} of
        {<<>>, <<>>} -> null;
        {<<>>, _} -> Text;
        _ ->
            Think = #{<<"type">> => <<"thinking">>,
                      <<"thinking">> => [#{<<"type">> => <<"text">>, <<"text">> => Reasoning}]},
            [Think | [#{<<"type">> => <<"text">>, <<"text">> => Text} || Text =/= <<>>]]
    end,
    Calls = case maps:get(<<"tool_calls">>, Message, null) of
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
call(#{<<"id">> := <<_, _/binary>> = Id, <<"function">> := #{<<"name">> := <<_, _/binary>> = Name} = Function}) ->
    {true, #{<<"id">> => tool_id(Id), <<"type">> => <<"function">>,
             <<"function">> => #{<<"name">> => Name,
                                 <<"arguments">> => maps:get(<<"arguments">>, Function, <<"{}">>)}}};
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
    lists:all(fun(C) -> (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z)
                        orelse (C >= $0 andalso C =< $9) end, binary_to_list(Id)).

%% ---- text ---------------------------------------------------------------

text(Value) when is_binary(Value) -> unicode:characters_to_list(Value);
text(Value) -> Value.

binary(Value) when is_binary(Value) -> Value;
binary(Value) -> unicode:characters_to_binary(text(Value)).
