-module(albedo_github_copilot).
%% GitHub device authorization and registry storage. Typed accounts.gleam owns
%% request selection, token exchange, endpoint precedence and cache expiry.

-export([device_start/0, cached_session/1, remember_session/3, forget_session/1]).

-define(DEFAULT_WEB, <<"https://github.com">>).
-define(DEFAULT_GITHUB_API, <<"https://api.github.com">>).
%% copilot.vim's public GitHub OAuth app: the device flow GitHub allows for a
%% Copilot client, borrowed the way every third-party client borrows one.
-define(CLIENT_ID, <<"Iv1.b507a08c87ecfe98">>).
-define(SCOPE, <<"read:user">>).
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
%% The daemon's lifetime, in albedo_registry's tables, so a request process that
%% exits does not take the cache with it: a minted token lives here, never on
%% disk, so a restart merely mints again.
-define(TOKENS, albedo_github_copilot_tokens).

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
        token_form => [
            {<<"client_id">>, ?CLIENT_ID},
            {<<"grant_type">>, <<"urn:ietf:params:oauth:grant-type:device_code">>}
        ],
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
            <<
                "This GitHub account is not signed up for GitHub Copilot. Sign up for Copilot Free at "
                "https://github.com/features/copilot/plans and connect again."
            >>;
        _ ->
            <<
                "This GitHub account has no GitHub Copilot access; it needs an active Copilot "
                "subscription or a seat from an organization."
            >>
    end.

oauth_credential(Access, User) ->
    Login = albedo_provider:optional_binary(maps:get(<<"login">>, User, <<>>)),
    Id =
        case Login of
            <<>> -> albedo_provider:fingerprint(Access);
            _ -> Login
        end,
    Label =
        case Login of
            <<>> -> <<"GitHub Copilot">>;
            _ -> Login
        end,
    Base = #{
        <<"type">> => <<"oauth">>,
        <<"access">> => Access,
        <<"accountId">> => Id,
        <<"login">> => Login,
        <<"label">> => Label
    },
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

%% Native registry ownership only; exchange and expiry policy are typed Gleam.
cached_session(Id) ->
    Now = erlang:system_time(millisecond),
    case albedo_registry:lookup(?TOKENS, Id) of
        {ok, {Value, Expires}} when Expires > Now -> {some, Value};
        _ -> none
    end.

remember_session(Id, Value, Expires) ->
    albedo_registry:register(?TOKENS, Id, {Value, Expires}),
    nil.

forget_session(Id) ->
    albedo_registry:forget(?TOKENS, Id),
    nil.

%% ---- headers ------------------------------------------------------------

%% GitHub's entitlement lookup uses the same editor identity as device sign-in.
github_headers(Token) ->
    [
        {"authorization", "token " ++ albedo_provider:text(Token)},
        {"user-agent", ?USER_AGENT},
        {"editor-version", ?EDITOR_VERSION},
        {"editor-plugin-version", ?EDITOR_PLUGIN},
        {"copilot-integration-id", ?INTEGRATION},
        {"x-github-api-version", ?USER_API_VERSION},
        {"accept", "application/json"}
    ].
