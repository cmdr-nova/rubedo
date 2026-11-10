-module(albedo_github_copilot).
%% GitHub Copilot provider: GitHub's device sign-in, the short-lived Copilot
%% token minted from a GitHub token, the models the account may pick, and the
%% account pool /login manages.
%%
%% A credential is an OAuth account from the device flow or a pasted GitHub
%% token saved as a key account; GITHUB_TOKEN in the daemon's environment is
%% read the same way. Copilot requests are authorized by a Copilot session
%% token, minted from the GitHub token at /copilot_internal/v2/token and good
%% for about half an hour. It is cached in memory for the daemon's lifetime and
%% never written to creds.json.
%%
%% The device flow is `albedo_device_flow`'s and the profile and credential
%% reading `albedo_provider`'s; what stays here is Copilot's own token exchange
%% and the account pool that exchange serves. The Copilot API is an
%% undocumented surface GitHub may change or restrict; see robot-docs/auth.md.

-export([device_start/0, account/1, access/3, expire/2, label/3, limited/4,
         models/2, listing/2, serves/2, default_base_url/0]).

-define(STORE, <<"github-copilot">>).
-define(DEFAULT_API, <<"https://api.githubcopilot.com">>).
-define(DEFAULT_WEB, <<"https://github.com">>).
-define(DEFAULT_GITHUB_API, <<"https://api.github.com">>).
%% copilot.vim's public GitHub OAuth app: the device flow GitHub allows for a
%% Copilot client, borrowed the way every third-party client borrows one.
-define(CLIENT_ID, <<"Iv1.b507a08c87ecfe98">>).
-define(SCOPE, <<"read:user">>).
-define(API_VERSION, <<"2026-08-01">>).
-define(USER_API_VERSION, <<"2025-04-01">>).
%% The client identity Copilot accepts, kept in step with `identity` in
%% albedo/harness/extensions/github_copilot/wire.gleam: GitHub refuses a `copilot-integration-id` it does not
%% know, and an integration cannot be registered. Borrowed with the OAuth app.
-define(EDITOR_VERSION, <<"vscode/1.104.1">>).
-define(EDITOR_PLUGIN, <<"copilot-chat/0.30.0">>).
-define(INTEGRATION, <<"vscode-chat">>).
-define(USER_AGENT, <<"GitHubCopilotChat/0.30.0">>).
-define(FETCH_TIMEOUT_MS, 10000).
-define(CONNECT_TIMEOUT_MS, 5000).
-define(REFRESH_SKEW_MS, 60000).
-define(DEFAULT_TOKEN_MS, 1500000).
-define(RAW_TOKEN_MS, 300000).
%% Used when a spent quota names no reset time.
-define(DEFAULT_LIMIT_MS, 900000).
%% Per-minute request limits clear within a minute.
-define(RATE_LIMIT_MS, 30000).
%% The daemon's lifetime, in albedo_registry's tables, so a request process that
%% exits does not take the cache with it: a minted token lives here, never on
%% disk, so a restart merely mints again.
-define(TOKENS, albedo_github_copilot_tokens).
-define(SERVED, albedo_github_copilot_served).

default_base_url() ->
    ?DEFAULT_API.

%% GitHub's API host for the Copilot token and entitlement lookups. It is
%% overridable, as is the web host below, so a test can run a sign-in offline.
github_api() ->
    override("COPILOT_GITHUB_API", ?DEFAULT_GITHUB_API).

web_base() ->
    override("COPILOT_GITHUB_WEB", ?DEFAULT_WEB).

override(Name, Default) ->
    case os:getenv(Name) of
        Value when is_list(Value), Value =/= "" ->
            unicode:characters_to_binary(string:trim(Value, trailing, "/"));
        _ ->
            Default
    end.

%% ---- device sign-in -----------------------------------------------------

device_start() ->
    albedo_device_flow:start(#{
        server => web_base(),
        code_path => <<"/login/device/code">>,
        token_path => <<"/login/oauth/access_token">>,
        encoding => form,
        code_form => [{<<"client_id">>, ?CLIENT_ID}, {<<"scope">>, ?SCOPE}],
        token_form => [{<<"client_id">>, ?CLIENT_ID},
                       {<<"grant_type">>, <<"urn:ietf:params:oauth:grant-type:device_code">>}],
        headers => [{"accept", "application/json"}, {"user-agent", ?EDITOR_VERSION}],
        progress => <<"Waiting for authorization in your browser…"/utf8>>,
        instructions => fun(Code, _Url) ->
            <<"Confirm code ", Code/binary, " in your browser, then authorize GitHub Copilot.">>
        end,
        credential => fun credential/1
    }).

%% A GitHub token is only worth storing if the account can chat: OAuth itself
%% succeeds for any GitHub account. A failed entitlement lookup is not a
%% denial, so only an explicit answer blocks the sign-in.
credential(#{<<"access_token">> := Access}) ->
    case copilot_user(Access) of
        {ok, #{<<"chat_enabled">> := false} = User} ->
            {error, entitlement_error(User)};
        {ok, User} ->
            {ok, oauth_credential(Access, User)};
        error ->
            {ok, oauth_credential(Access, #{})}
    end.

entitlement_error(User) ->
    case maps:get(<<"can_signup_for_limited">>, User, false) of
        true ->
            <<"This GitHub account is not signed up for GitHub Copilot. Sign up for Copilot Free at "
              "https://github.com/features/copilot/plans and connect again.">>;
        _ ->
            <<"This GitHub account has no GitHub Copilot access; it needs an active Copilot "
              "subscription or a seat from an organization.">>
    end.

oauth_credential(Access, User) ->
    Login = albedo_provider:optional_binary(maps:get(<<"login">>, User, <<>>)),
    Id = case Login of
        <<>> -> albedo_provider:fingerprint(Access);
        _ -> Login
    end,
    Label = case Login of
        <<>> -> <<"GitHub Copilot">>;
        _ -> Login
    end,
    Base = #{<<"type">> => <<"oauth">>, <<"access">> => Access,
             <<"accountId">> => Id, <<"login">> => Login, <<"label">> => Label},
    case api_endpoint(User) of
        <<>> -> Base;
        Api -> Base#{<<"endpointsApi">> => Api}
    end.

copilot_user(Access) ->
    Url = <<(github_api())/binary, "/copilot_internal/user">>,
    case albedo_http:get(Url, github_headers(Access), ?FETCH_TIMEOUT_MS, ?CONNECT_TIMEOUT_MS) of
        {ok, {200, _, Body}} ->
            case albedo_provider:decode(Body) of
                User when is_map(User) -> {ok, User};
                _ -> error
            end;
        _ ->
            error
    end.

api_endpoint(Value) when is_map(Value) ->
    case maps:get(<<"endpoints">>, Value, undefined) of
        #{<<"api">> := <<_, _/binary>> = Api} -> albedo_provider:trimmed(Api);
        _ -> <<>>
    end;
api_endpoint(_) ->
    <<>>.

%% ---- accounts -----------------------------------------------------------

%% How /login names a stored account.
account(#{<<"type">> := <<"oauth">>} = Credential) ->
    Id = albedo_provider:optional_binary(maps:get(<<"accountId">>, Credential, <<>>)),
    Label = albedo_provider:first_nonempty([maps:get(<<"login">>, Credential, <<>>),
                                            maps:get(<<"label">>, Credential, <<>>),
                                            Id,
                                            <<"GitHub Copilot">>]),
    detail(Id, Label, Credential, <<"github copilot \xc2\xb7 oauth">>);
account(#{<<"apiKey">> := <<_, _/binary>> = Key} = Credential) ->
    Label = albedo_provider:first_nonempty([maps:get(<<"label">>, Credential, <<>>),
                                            albedo_key_accounts:label(Key)]),
    detail(albedo_key_accounts:label(Key), Label, Credential,
           <<"github copilot \xc2\xb7 token">>);
account(_) ->
    {account, <<>>, <<"invalid GitHub Copilot account">>, <<>>, false}.

detail(Id, Label, Credential, Kind) ->
    case maps:get(<<"selected">>, Credential, false) =:= true of
        true -> {account, Id, Label, <<Kind/binary, " \xc2\xb7 selected">>, true};
        false -> {account, Id, Label, Kind, false}
    end.

%% The session's endpoint and Copilot token. A profile with its own token, a
%% pinned account or an explicit rotation uses exactly those; otherwise the
%% selected saved account, then the first, then GITHUB_TOKEN.
access(Home0, Profile0, Session0) ->
    Home = albedo_provider:text(Home0),
    Profile = albedo_provider:binary(Profile0),
    Session = albedo_provider:binary(Session0),
    case candidates(Home, Profile) of
        {ok, [_ | _] = Values} ->
            [First | _] = albedo_accounts:order(?STORE, Values, Session, fun identity/1),
            albedo_accounts:remember(?STORE, Session, identity(First)),
            session_for(Home, Profile, First);
        {ok, []} ->
            {error, <<"GitHub Copilot is not signed in; run /login to add a GitHub account, "
                      "or set GITHUB_TOKEN">>};
        Error ->
            Error
    end.

session_for(Home, Profile, Value) ->
    case github_token(Value) of
        <<>> ->
            {error, <<"This GitHub Copilot account has no GitHub token; run /login">>};
        Github ->
            case copilot_token(Github) of
                {ok, #{<<"token">> := Token, <<"api">> := Minted}} ->
                    Endpoint = endpoint(Home, Profile, Value, Minted),
                    remember_served(Token, albedo_provider:fingerprint(Github),
                                    identity(Value), account_label(Value)),
                    {ok, {Endpoint, Token}};
                {error, _} = Error ->
                    Error
            end
    end.

github_token(#{<<"type">> := <<"oauth">>, <<"access">> := <<_, _/binary>> = Access}) -> Access;
github_token(#{<<"apiKey">> := <<_, _/binary>> = Key}) -> Key;
github_token(_) -> <<>>.

account_label(#{<<"login">> := <<_, _/binary>> = Login}) -> Login;
account_label(#{<<"label">> := <<_, _/binary>> = Label}) -> Label;
account_label(_) -> <<"GitHub Copilot">>.

candidates(Home, Profile) ->
    Settings = albedo_provider:profile_settings(Home, Profile),
    Bound = maps:get(<<"apiKey">>, Settings, <<>>) =/= <<>>
        orelse maps:get(<<"accountId">>, Settings, null) =/= null
        orelse maps:get(<<"accountIds">>, Settings, null) =/= null,
    case Bound of
        true ->
            case maps:get(<<"apiKey">>, Settings, <<>>) of
                <<_, _/binary>> = Key ->
                    {ok, [#{<<"apiKey">> => Key, <<"label">> => Profile}]};
                _ ->
                    Values = albedo_provider:saved_values(Home, ?STORE)
                        ++ albedo_provider:env_values(Home, ?STORE,
                                                      maps:get(<<"baseUrl">>, Settings, <<>>)),
                    albedo_credentials:bound_values(Home, Profile, Values)
            end;
        false ->
            Values = albedo_provider:unlimited_first(
                albedo_provider:selected(
                    [Value || Value <- albedo_provider:saved_values(Home, ?STORE),
                              github_token(Value) =/= <<>>]))
                ++ albedo_provider:env_values(Home, ?STORE,
                                              maps:get(<<"baseUrl">>, Settings, <<>>)),
            {ok, lists:sublist(Values, 1)}
    end.

%% The profile's base url, the account's own endpoint, the endpoint the minted
%% token named, then GitHub's default.
endpoint(Home, Profile, Value, Minted) ->
    Requested = albedo_provider:trimmed(
        maps:get(<<"baseUrl">>, albedo_provider:profile_settings(Home, Profile), <<>>)),
    albedo_provider:first_nonempty([Requested,
                                    maps:get(<<"endpointsApi">>, Value, <<>>),
                                    Minted,
                                    ?DEFAULT_API]).

identity(#{<<"accountId">> := <<_, _/binary>> = Id}) -> Id;
identity(#{<<"apiKey">> := <<_, _/binary>>} = Value) -> albedo_key_accounts:identity(Value);
identity(#{<<"access">> := <<_, _/binary>> = Access}) -> albedo_provider:fingerprint(Access);
identity(_) -> <<>>.

%% Forget a minted token: a rejected credential, or a token the API says is
%% stale, is minted again on the next request. The mint is cached under the
%% GitHub token, so the account it was minted for is what drops it.
expire(_Home0, Token0) ->
    Token = albedo_provider:binary(Token0),
    case lookup_served(Token) of
        {ok, Github, _Id, _Label} -> albedo_registry:forget(?TOKENS, Github);
        error -> ok
    end,
    albedo_registry:forget(?SERVED, albedo_provider:fingerprint(Token)),
    ok.

%% The label of the account that served, without ever naming a credential.
label(_Home0, _Profile0, Token0) ->
    Token = albedo_provider:binary(Token0),
    case lookup_served(Token) of
        {ok, _Github, _Id, Label} -> Label;
        error -> albedo_key_accounts:label(Token)
    end.

%% ---- limits -------------------------------------------------------------

%% Records the limit a 429 reports against the account that met it and names
%% the account the next turn would use.
limited(Home0, Profile0, Token0, Body0) ->
    Home = albedo_provider:text(Home0),
    Profile = albedo_provider:binary(Profile0),
    Body = albedo_provider:binary(Body0),
    Lasting = 'albedo@harness@rotation':key_lasting(Body)
        orelse binary:match(string:lowercase(Body), [<<"quota">>, <<"rate limit">>]) =/= nomatch,
    Until = erlang:system_time(millisecond) + case Lasting of
        true -> ?DEFAULT_LIMIT_MS;
        false -> ?RATE_LIMIT_MS
    end,
    case served_account(Home, Profile, albedo_provider:binary(Token0)) of
        {ok, Value} ->
            mark(Home, Value, Until),
            Next = next_account(Home, Profile, identity(Value)),
            {ok, {limited, <<>>, albedo_accounts:local_time(Until), Next, Lasting}};
        error ->
            {error, <<"The GitHub Copilot account that met this limit is no longer available">>}
    end.

served_account(Home, Profile, Token) ->
    case lookup_served(Token) of
        {ok, _Github, Id, _Label} ->
            case candidates(Home, Profile) of
                {ok, Values} ->
                    case [Value || Value <- Values, identity(Value) =:= Id] of
                        [Value | _] -> {ok, Value};
                        [] -> error
                    end;
                _ ->
                    error
            end;
        error ->
            error
    end.

mark(Home, Value, Until) ->
    Path = albedo_credentials:creds_path(Home),
    Id = identity(Value),
    case maps:get(<<"_albedo_account_id">>, Value, undefined) of
        undefined -> albedo_accounts:note(?STORE, Id, Until);
        _ -> albedo_accounts:mark(Path, ?STORE,
                fun(Candidate) -> identity(Candidate) =:= Id end, Until)
    end.

next_account(Home, Profile, Used) ->
    Now = erlang:system_time(millisecond),
    case candidates(Home, Profile) of
        {ok, Values} ->
            case [Value || Value <- Values, identity(Value) =/= Used,
                            not albedo_accounts:limited(Value, Now)] of
                [Next | _] -> account_label(Next);
                [] -> <<>>
            end;
        _ ->
            <<>>
    end.

%% ---- models -------------------------------------------------------------

%% The models the account may pick that can call tools. The host caches the
%% list (albedo_model_lists).
models(Home, Endpoint0) ->
    case asked(albedo_provider:text(Home), albedo_provider:binary(Endpoint0)) of
        {ok, {Endpoint, Token}} -> fetch(Endpoint, Token);
        Error -> Error
    end.

%% The host cache key for that list: the endpoint and the account it is asked
%% for, since entitlement differs per account.
listing(Home, Endpoint0) ->
    case asked(albedo_provider:text(Home), albedo_provider:binary(Endpoint0)) of
        {ok, {Endpoint, _Token}} ->
            case asked_account(albedo_provider:text(Home), albedo_provider:binary(Endpoint0)) of
                {ok, Id, _Value, _Requested} -> {ok, <<Endpoint/binary, 0, Id/binary>>};
                _ -> {error, nil}
            end;
        _ ->
            {error, nil}
    end.

asked(Home, Endpoint0) ->
    case asked_account(Home, Endpoint0) of
        {ok, _Id, Value, Requested} ->
            case github_token(Value) of
                <<>> ->
                    {error, <<"No GitHub token">>};
                Github ->
                    case copilot_token(Github) of
                        {ok, #{<<"token">> := Token, <<"api">> := Minted}} ->
                            {ok, {albedo_provider:first_nonempty(
                                      [Requested,
                                       maps:get(<<"endpointsApi">>, Value, <<>>),
                                       Minted,
                                       ?DEFAULT_API]),
                                  Token}};
                        Error ->
                            Error
                    end
            end;
        Error ->
            Error
    end.

%% Any account may list models: the endpoint asked for first, else whatever
%% account is visible.
asked_account(Home, Endpoint0) ->
    Requested = albedo_provider:trimmed(Endpoint0),
    case candidates(Home, <<>>) of
        {ok, [Value | _]} -> {ok, identity(Value), Value, Requested};
        {ok, []} -> {error, <<"no GitHub Copilot account">>};
        Error -> Error
    end.

fetch(Endpoint, Token) ->
    Url = <<Endpoint/binary, "/models">>,
    case albedo_http:get(Url, copilot_headers(Token), ?FETCH_TIMEOUT_MS, ?CONNECT_TIMEOUT_MS) of
        {ok, {200, _, Body}} ->
            chat_models(Body);
        {ok, {401, _, _}} ->
            {error, <<"GitHub Copilot refused the credential">>};
        {ok, {Status, _, _}} ->
            {error, iolist_to_binary(io_lib:format("endpoint returned HTTP ~B", [Status]))};
        {error, Reason} ->
            {error, iolist_to_binary(io_lib:format("could not reach endpoint: ~p", [Reason]))}
    end.

%% A disabled model or one that cannot call tools cannot run a session.
chat_models(Body) ->
    case albedo_provider:decode(Body) of
        #{<<"data">> := List} when is_list(List) ->
            Ids = lists:usort([model_id(Model) || Model <- List, usable_model(Model)]),
            case [Id || Id <- Ids, Id =/= <<>>] of
                [] -> {error, <<"endpoint listed no chat models">>};
                Usable -> {ok, Usable}
            end;
        _ ->
            {error, <<"unexpected /models response shape">>}
    end.

model_id(#{<<"id">> := <<_, _/binary>> = Id}) -> Id;
model_id(_) -> <<>>.

usable_model(#{<<"policy">> := #{<<"state">> := <<"disabled">>}}) -> false;
usable_model(#{<<"capabilities">> := #{<<"supports">> := #{<<"tool_calls">> := false}}}) -> false;
usable_model(#{<<"model_picker_enabled">> := false}) -> false;
usable_model(_) -> true.

%% Whether `Endpoint` is the Copilot API, or a base url a Copilot profile names
%% (which is how a test points one at a fake).
serves(Home0, Endpoint0) ->
    Endpoint = albedo_provider:trimmed(Endpoint0),
    case Endpoint of
        ?DEFAULT_API -> true;
        <<>> -> false;
        _ -> copilot_host(Endpoint)
             orelse albedo_provider:names_endpoint(albedo_provider:text(Home0), ?STORE, Endpoint)
    end.

copilot_host(Endpoint) ->
    case uri_string:parse(Endpoint) of
        #{host := Host} when is_binary(Host) ->
            Lower = string:lowercase(Host),
            Lower =:= <<"api.githubcopilot.com">>
                orelse binary:match(Lower, <<".githubcopilot.com">>) =/= nomatch
                orelse binary:match(Lower, <<"copilot-api.">>) =/= nomatch;
        _ ->
            false
    end.

%% ---- copilot session tokens --------------------------------------------

%% A GitHub token trades for a Copilot token at GitHub's exchange. A token
%% GitHub will not trade (some personal access tokens) is sent as it is, which
%% is what the Copilot clients do.
copilot_token(<<>>) ->
    {error, <<"This GitHub Copilot account has no GitHub token; run /login">>};
copilot_token(Github) ->
    Id = albedo_provider:fingerprint(Github),
    case cached(Id) of
        {ok, Value} -> {ok, Value};
        none -> mint(Github, Id)
    end.

mint(Github, Id) ->
    Url = <<(github_api())/binary, "/copilot_internal/v2/token">>,
    case albedo_http:get(Url, github_headers(Github), ?FETCH_TIMEOUT_MS, ?CONNECT_TIMEOUT_MS) of
        {ok, {200, _, Body}} ->
            case albedo_provider:decode(Body) of
                #{<<"token">> := <<_, _/binary>> = Token} = Minted ->
                    Api = case api_endpoint(Minted) of
                        <<>> -> ?DEFAULT_API;
                        Endpoint -> Endpoint
                    end,
                    Value = #{<<"token">> => Token, <<"api">> => Api},
                    remember(Id, Value, expiry(Minted)),
                    {ok, Value};
                _ ->
                    {error, <<"GitHub returned an incomplete Copilot token response.">>}
            end;
        {ok, {401, _, _}} ->
            {error, <<"GitHub rejected this token; run /login to sign in again">>};
        {ok, {403, _, _}} ->
            untraded(Github, Id);
        {ok, {404, _, _}} ->
            untraded(Github, Id);
        {ok, {Status, _, Body}} ->
            {error, albedo_http:failure(<<"GitHub Copilot token exchange">>, Status, Body)};
        {error, Reason} ->
            {error, iolist_to_binary(io_lib:format("could not reach GitHub: ~p", [Reason]))}
    end.

%% GitHub offers no exchange for this token: send it to the Copilot API
%% directly, the way copilot.vim does.
untraded(Github, Id) ->
    Value = #{<<"token">> => Github, <<"api">> => ?DEFAULT_API},
    remember(Id, Value, erlang:system_time(millisecond) + ?RAW_TOKEN_MS),
    {ok, Value}.

%% `refresh_in` counts seconds from now, so it cannot be misread. `expires_at`
%% is absolute and GitHub reports it in seconds; reading it as milliseconds made
%% every mint look already expired, so the token was minted again on every
%% request. A value large enough to be milliseconds is read as one.
expiry(Minted) ->
    case to_int(maps:get(<<"refresh_in">>, Minted, 0)) of
        0 -> absolute_expiry(Minted);
        Seconds ->
            erlang:system_time(millisecond) + max(Seconds * 1000 - ?REFRESH_SKEW_MS, 1000)
    end.

absolute_expiry(#{<<"expires_at">> := At}) ->
    case to_int(At) of
        0 -> default_expiry();
        Value when Value > 100000000000 -> future(Value);
        Seconds -> future(Seconds * 1000)
    end;
absolute_expiry(_) ->
    default_expiry().

future(At) ->
    max(At - ?REFRESH_SKEW_MS, erlang:system_time(millisecond)).

default_expiry() ->
    erlang:system_time(millisecond) + ?DEFAULT_TOKEN_MS - ?REFRESH_SKEW_MS.

to_int(Value) when is_integer(Value) -> Value;
to_int(Value) when is_float(Value) -> round(Value);
to_int(Value) when is_binary(Value) ->
    try binary_to_integer(Value) catch _:_ -> 0 end;
to_int(_) -> 0.

cached(Id) ->
    Now = erlang:system_time(millisecond),
    case albedo_registry:lookup(?TOKENS, Id) of
        {ok, {Value, Expires}} when Expires > Now -> {ok, Value};
        _ -> none
    end.

remember(Id, Value, Expires) ->
    albedo_registry:register(?TOKENS, Id, {Value, Expires}),
    ok.

%% Which account a Copilot token was minted for, and which GitHub token it was
%% minted from: the label a request reports, the account a 429 marks, and the
%% mint `expire/2` drops all come from here.
remember_served(Token, Github, Id, Label) ->
    albedo_registry:register(?SERVED, albedo_provider:fingerprint(Token),
                             {Github, Id, Label}),
    ok.

lookup_served(Token) ->
    case albedo_registry:lookup(?SERVED, albedo_provider:fingerprint(Token)) of
        {ok, {Github, Id, Label}} -> {ok, Github, Id, Label};
        undefined -> error
    end.

%% ---- headers ------------------------------------------------------------

%% Copilot's client headers. GitHub's model endpoint refuses a client it cannot
%% identify, so the editor identity is sent on every call.
copilot_headers(Token) ->
    [{"authorization", "Bearer " ++ albedo_provider:text(Token)},
     {"user-agent", ?USER_AGENT},
     {"editor-version", ?EDITOR_VERSION},
     {"editor-plugin-version", ?EDITOR_PLUGIN},
     {"copilot-integration-id", ?INTEGRATION},
     {"x-github-api-version", ?API_VERSION},
     {"accept", "application/json"}].

github_headers(Token) ->
    [{"authorization", "token " ++ albedo_provider:text(Token)},
     {"user-agent", ?USER_AGENT},
     {"editor-version", ?EDITOR_VERSION},
     {"editor-plugin-version", ?EDITOR_PLUGIN},
     {"copilot-integration-id", ?INTEGRATION},
     {"x-github-api-version", ?USER_API_VERSION},
     {"accept", "application/json"}].
