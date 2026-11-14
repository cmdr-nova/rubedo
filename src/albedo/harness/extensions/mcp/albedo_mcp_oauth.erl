-module(albedo_mcp_oauth).
%% OAuth for streamable HTTP MCP servers, as the MCP authorization spec asks
%% (2025-11-25 and 2026-07-28 basic/authorization): Protected Resource
%% Metadata discovery (RFC 9728), authorization server metadata (RFC 8414 and
%% OpenID Connect discovery, in the spec's order), a configured client or
%% Dynamic Client Registration (RFC 7591), the authorization code flow with
%% PKCE S256 and the resource parameter (RFC 8707), refresh, and step-up on
%% insufficient_scope. The sign-in service (oauth_flows) runs the browser half: its loopback
%% listener, state check and paste race.
%%
%% Each server's sign-in lives in creds.json under mcp.<server>.oauth, never
%% in extension settings. Its `state` is needs_sign_in, signed_in or
%% signed_out; `resource` is the server URL it belongs to, so a record left
%% by a server of the same name at another URL is never sent anywhere.

-export([
    access/4,
    challenged/5,
    discover/2,
    authorize/2,
    exchange/4,
    account/2,
    signed_in/3,
    signed_out/1
]).

-define(SKEW_MS, 60000).
-define(REFRESH_WAIT_MS, 30000).
-define(FETCH_MS, 15000).
-define(MAX_BODY, 1048576).

%% ---- tokens for requests ------------------------------------------------

%% The bearer token for the next request to `Url`: {ok, none} when the server
%% has no sign-in, {ok, {some, Token}}, or {error, Reason} when it needs one.
%% `Rejected` is the token the server just refused with 401, which is
%% refreshed once unless another request already replaced it. Refreshes of
%% one server are single-flight; a refresh the authorization server refuses
%% marks the server as needing sign-in instead of trying again.
access(Home, Name, Url, Rejected) ->
    case record(Home, Name, Url) of
        none ->
            {ok, none};
        Record ->
            case usable(Record, Rejected) of
                {ok, Token} -> {ok, {some, Token}};
                stale -> refreshed(Home, Name, Url, Rejected);
                {error, Reason} -> {error, Reason}
            end
    end.

usable(#{<<"state">> := <<"signed_in">>, <<"access">> := Token} = Record, Rejected) when
    is_binary(Token)
->
    Fresh =
        case maps:get(<<"expires">>, Record, null) of
            Expires when is_integer(Expires) -> Expires - now_ms() > ?SKEW_MS;
            _ -> true
        end,
    case {Fresh, Rejected} of
        {true, none} -> {ok, Token};
        {true, {some, Other}} when Other =/= Token -> {ok, Token};
        _ -> stale
    end;
usable(Record, _) ->
    {error, reason(Record)}.

refreshed(Home, Name, Url, Rejected) ->
    Run = fun() ->
        case record(Home, Name, Url) of
            none ->
                {ok, none};
            Record ->
                case usable(Record, Rejected) of
                    {ok, Token} -> {ok, {some, Token}};
                    {error, Reason} -> {error, Reason};
                    stale -> refresh(Home, Name, Url, Record, Rejected)
                end
        end
    end,
    case albedo_lock:trans({?MODULE, Home, Name}, Run, ?REFRESH_WAIT_MS) of
        {ok, Result} -> Result;
        busy -> {error, <<"the sign-in is still refreshing">>}
    end.

refresh(Home, Name, Url, #{<<"refresh">> := Refresh} = Record, Rejected) when is_binary(Refresh) ->
    Form = [
        {<<"grant_type">>, <<"refresh_token">>},
        {<<"refresh_token">>, Refresh},
        {<<"resource">>, maps:get(<<"resourceParameter">>, Record, Url)}
    ],
    case token_request(Record, Form) of
        {ok, Tokens} ->
            Next = with_tokens(Record, Tokens, maps:get(<<"scope">>, Record, null)),
            update(Home, Name, Url, fun(_) -> Next end),
            {ok, {some, maps:get(<<"access">>, Next)}};
        {refused, _} ->
            Reason = <<"the saved sign-in expired; sign in again">>,
            update(Home, Name, Url, fun(Current) -> needs_sign_in(Current, Reason) end),
            {error, Reason};
        {error, Reason} ->
            %% The authorization server could not be asked: a token that has
            %% not been refused yet is still worth sending.
            case {Rejected, maps:get(<<"access">>, Record, null)} of
                {none, Token} when is_binary(Token) -> {ok, {some, Token}};
                _ -> {error, <<"could not refresh the sign-in: ", Reason/binary>>}
            end
    end;
refresh(Home, Name, Url, _, _) ->
    Reason = <<"the sign-in expired; sign in again">>,
    update(Home, Name, Url, fun(Current) -> needs_sign_in(Current, Reason) end),
    {error, Reason}.

%% Records what a 401 or 403 from the server says and returns the reason the
%% request cannot go on. A 401 to a server without a sign-in, or one whose
%% token was refused even after a refresh, needs sign-in; a 403
%% insufficient_scope keeps the token and asks for the wider scope, the
%% union of what was asked before and what the challenge names (2026-07-28
%% basic/authorization, "Step-Up Authorization Flow").
challenged(Home, Name, Url, Status, Header) ->
    Challenge = parse_challenge(Header),
    Metadata = maps:get(<<"resource_metadata">>, Challenge, null),
    Scope = maps:get(<<"scope">>, Challenge, null),
    case {Status, maps:get(<<"error">>, Challenge, null)} of
        {403, <<"insufficient_scope">>} ->
            Wider = union(requested(record(Home, Name, Url)), Scope),
            Reason =
                <<"the server needs wider access (", Wider/binary, "); sign in again to grant it">>,
            update(Home, Name, Url, fun(Current) ->
                with_challenge(
                    Current#{<<"stepUp">> => Wider, <<"reason">> => Reason}, Metadata, null
                )
            end),
            Reason;
        _ ->
            Reason =
                case record(Home, Name, Url) of
                    #{<<"state">> := <<"signed_in">>} ->
                        <<"the server refused the saved sign-in; sign in again">>;
                    #{<<"state">> := <<"signed_out">>} ->
                        <<"signed out">>;
                    _ ->
                        <<"the server asks you to sign in">>
                end,
            update(Home, Name, Url, fun(Current) ->
                with_challenge(needs_sign_in(Current, Reason), Metadata, Scope)
            end),
            Reason
    end.

with_challenge(Record, Metadata, Scope) ->
    Keep = fun
        (_, null, R) -> R;
        (Key, Value, R) when is_binary(Value) -> R#{Key => Value};
        (_, _, R) -> R
    end,
    Keep(<<"challengeScope">>, Scope, Keep(<<"resourceMetadata">>, Metadata, Record)).

needs_sign_in(Record, Reason) ->
    (maps:without([<<"access">>, <<"refresh">>, <<"expires">>], Record))#{
        <<"state">> => <<"needs_sign_in">>, <<"reason">> => Reason
    }.

%% A record whose tokens are dropped by the user; what the server asked for
%% and the client it registered stay for the next sign-in.
signed_out(Record) when is_map(Record) ->
    (maps:without([<<"access">>, <<"refresh">>, <<"expires">>, <<"reason">>, <<"label">>], Record))#{
        <<"state">> => <<"signed_out">>
    };
signed_out(_) ->
    #{<<"state">> => <<"signed_out">>}.

reason(#{<<"state">> := <<"signed_out">>}) -> <<"signed out">>;
reason(#{<<"reason">> := Reason}) when is_binary(Reason) -> Reason;
reason(_) -> <<"the server asks you to sign in">>.

requested(#{<<"stepUp">> := Scope}) when is_binary(Scope) -> Scope;
requested(#{<<"scope">> := Scope}) when is_binary(Scope) -> Scope;
requested(#{<<"challengeScope">> := Scope}) when is_binary(Scope) -> Scope;
requested(_) -> null.

union(null, null) ->
    <<>>;
union(A, null) ->
    A;
union(null, B) ->
    B;
union(A, B) ->
    Words =
        string:lexemes(A, " ") ++
            [W || W <- string:lexemes(B, " "), not lists:member(W, string:lexemes(A, " "))],
    iolist_to_binary(lists:join(<<" ">>, Words)).

%% The `Bearer` parameters of a WWW-Authenticate value (RFC 6750 section 3,
%% RFC 9728 section 5.1), lower-cased names to unquoted values.
parse_challenge(Header) when is_binary(Header) ->
    Bearer =
        case re:run(Header, <<"(?i)\\bbearer\\b(.*)">>, [{capture, [1], binary}]) of
            {match, [Rest]} -> Rest;
            nomatch -> <<>>
        end,
    case
        re:run(
            Bearer,
            <<"([A-Za-z_]+)\\s*=\\s*(?:\"((?:[^\"\\\\]|\\\\.)*)\"|([^,\\s]*))">>,
            [global, {capture, all_but_first, binary}]
        )
    of
        {match, Pairs} ->
            maps:from_list([
                {string:lowercase(Key), unquote(Quoted, Token)}
             || [Key, Quoted, Token | _] <- [P ++ [<<>>] || P <- Pairs]
            ]);
        nomatch ->
            #{}
    end;
parse_challenge(_) ->
    #{}.

unquote(<<>>, Token) -> Token;
unquote(Quoted, _) -> re:replace(Quoted, <<"\\\\(.)">>, <<"\\1">>, [global, {return, binary}]).

%% ---- sign-in ------------------------------------------------------------

%% Everything a sign-in needs before the browser opens: the server's
%% protected resource metadata, its authorization server's metadata, the
%% scope to ask for and how albedo is known to that server.
discover(Home, Name) ->
    try
        Url = server_url(Home, Name),
        Record =
            case record(Home, Name, Url) of
                none -> #{};
                R -> R
            end,
        Resource = protected_resource(Url, maps:get(<<"resourceMetadata">>, Record, null)),
        Parameter = resource_parameter(Url, maps:get(<<"resource">>, Resource, null)),
        Issuer =
            case maps:get(<<"authorization_servers">>, Resource, []) of
                [First | _] when is_binary(First) -> First;
                _ -> fail(<<"the server names no authorization server">>)
            end,
        allowed_endpoint(Url, Issuer),
        Metadata = authorization_server(Url, Issuer),
        Methods = maps:get(<<"code_challenge_methods_supported">>, Metadata, []),
        case is_list(Methods) andalso lists:member(<<"S256">>, Methods) of
            true -> ok;
            false -> fail(<<"the authorization server does not support PKCE with S256">>)
        end,
        Client = client(Home, Name, Metadata),
        {ok, #{
            home => Home,
            name => Name,
            url => Url,
            resource => Parameter,
            metadata_url => maps:get(<<"resourceMetadata">>, Record, null),
            issuer => Issuer,
            metadata => Metadata,
            client => Client,
            scope => scope(Record, Resource, Metadata)
        }}
    catch
        throw:{mcp_oauth, Reason} -> {error, Reason};
        _:_ -> {error, <<"could not prepare the sign-in">>}
    end.

server_url(Home, Name) ->
    Extensions = albedo_settings_store:read(Home, <<"extensions.json">>),
    Servers = albedo_settings_store:object(
        <<"servers">>, albedo_settings_store:object(<<"mcp">>, Extensions)
    ),
    case maps:get(Name, Servers, null) of
        #{<<"type">> := <<"http">>, <<"url">> := Url} when is_binary(Url) -> Url;
        null -> fail(<<"no MCP server is named ", Name/binary>>);
        _ -> fail(<<"only HTTP MCP servers sign in">>)
    end.

%% The resource metadata the 401 named, else the well-known locations in the
%% spec's order: under the endpoint's path, then at the root.
protected_resource(Url, Named) ->
    #{scheme := Scheme, host := Host} = Parsed = uri_string:parse(Url),
    Origin = origin(Scheme, Host, maps:get(port, Parsed, undefined)),
    Path = string:trim(maps:get(path, Parsed, <<>>), trailing, "/"),
    WellKnown =
        [<<Origin/binary, "/.well-known/oauth-protected-resource", Path/binary>> || Path =/= <<>>] ++
            [<<Origin/binary, "/.well-known/oauth-protected-resource">>],
    Candidates =
        case Named of
            Value when is_binary(Value) ->
                allowed_endpoint(Url, Value),
                [Value];
            _ ->
                WellKnown
        end,
    first_document(
        Candidates,
        fun(Document) -> is_list(maps:get(<<"authorization_servers">>, Document, null)) end,
        <<"the server publishes no protected resource metadata">>
    ).

%% The resource parameter: the metadata's `resource` when the server URL is
%% it or lies under it (RFC 9728 section 3.3), else the server URL.
resource_parameter(Url, null) ->
    canonical(Url);
resource_parameter(Url, Resource) when is_binary(Resource) ->
    Canonical = canonical(Resource),
    Server = canonical(Url),
    case Server =:= Canonical orelse string:prefix(Server, <<Canonical/binary, "/">>) =/= nomatch of
        true -> Canonical;
        false -> fail(<<"the server's metadata names another resource">>)
    end;
resource_parameter(_, _) ->
    fail(<<"the server's metadata names no valid resource">>).

canonical(Url) ->
    #{scheme := Scheme, host := Host} = Parsed = uri_string:parse(Url),
    Path = string:trim(maps:get(path, Parsed, <<>>), trailing, "/"),
    Query =
        case maps:get(query, Parsed, undefined) of
            undefined -> <<>>;
            Q -> <<"?", Q/binary>>
        end,
    <<
        (origin(
            string:lowercase(Scheme), string:lowercase(Host), maps:get(port, Parsed, undefined)
        ))/binary,
        Path/binary,
        Query/binary
    >>.

origin(Scheme, Host, Port) ->
    Bracketed =
        case binary:match(Host, <<":">>) of
            nomatch -> Host;
            _ -> <<"[", Host/binary, "]">>
        end,
    case Port of
        undefined -> <<Scheme/binary, "://", Bracketed/binary>>;
        _ -> <<Scheme/binary, "://", Bracketed/binary, ":", (integer_to_binary(Port))/binary>>
    end.

%% RFC 8414 metadata, then OpenID Connect discovery, as the spec orders them
%% for an issuer with and without a path; a document whose `issuer` is not
%% the one asked for is not used.
authorization_server(Url, Issuer) ->
    #{scheme := Scheme, host := Host} = Parsed = uri_string:parse(Issuer),
    Origin = origin(Scheme, Host, maps:get(port, Parsed, undefined)),
    Path = string:trim(maps:get(path, Parsed, <<>>), trailing, "/"),
    Candidates =
        case Path of
            <<>> ->
                [
                    <<Origin/binary, "/.well-known/oauth-authorization-server">>,
                    <<Origin/binary, "/.well-known/openid-configuration">>
                ];
            _ ->
                [
                    <<Origin/binary, "/.well-known/oauth-authorization-server", Path/binary>>,
                    <<Origin/binary, "/.well-known/openid-configuration", Path/binary>>,
                    <<Origin/binary, Path/binary, "/.well-known/openid-configuration">>
                ]
        end,
    Metadata = first_document(
        Candidates,
        fun(Document) -> maps:get(<<"issuer">>, Document, null) =:= Issuer end,
        <<"the authorization server publishes no metadata for its issuer">>
    ),
    lists:foreach(
        fun(Key) ->
            case maps:get(Key, Metadata, null) of
                Endpoint when is_binary(Endpoint) -> allowed_endpoint(Url, Endpoint);
                null when Key =:= <<"registration_endpoint">> -> ok;
                _ -> fail(<<"the authorization server metadata has no ", Key/binary>>)
            end
        end,
        [<<"authorization_endpoint">>, <<"token_endpoint">>, <<"registration_endpoint">>]
    ),
    Metadata.

first_document([], _, Reason) ->
    fail(Reason);
first_document([Candidate | Rest], Valid, Reason) ->
    case fetch_json(get, Candidate, [], none) of
        {ok, 200, Document} when is_map(Document) ->
            case Valid(Document) of
                true -> Document;
                false -> first_document(Rest, Valid, Reason)
            end;
        _ ->
            first_document(Rest, Valid, Reason)
    end.

%% Authorization server endpoints must use https (2025-11-25
%% basic/authorization, "Communication Security"); a server the user reaches
%% over plain http on a network they trust may name plain http ones too.
allowed_endpoint(Url, Endpoint) ->
    Http = string:prefix(Url, <<"http://">>) =/= nomatch,
    case albedo_mcp:url_allowed(Endpoint) of
        true ->
            case string:prefix(Endpoint, <<"https://">>) =/= nomatch orelse Http of
                true -> ok;
                false -> fail(<<"the authorization server must use https">>)
            end;
        false ->
            fail(<<"the authorization server named an invalid URL">>)
    end.

%% The scope to ask for: a pending step-up, else the 401's scope, else the
%% resource's scopes_supported (2026-07-28 basic/authorization, "Scope
%% Selection Strategy"), with offline_access when the authorization server
%% lists it, so a refresh token may come back.
scope(Record, Resource, Metadata) ->
    Base =
        case requested(Record) of
            null ->
                case maps:get(<<"scopes_supported">>, Resource, null) of
                    Scopes when is_list(Scopes), Scopes =/= [] ->
                        iolist_to_binary(lists:join(<<" ">>, Scopes));
                    _ ->
                        null
                end;
            Scope ->
                Scope
        end,
    Offline = lists:member(
        <<"offline_access">>,
        case maps:get(<<"scopes_supported">>, Metadata, []) of
            L when is_list(L) -> L;
            _ -> []
        end
    ),
    case {Base, Offline} of
        {null, true} -> <<"offline_access">>;
        {null, false} -> null;
        {_, true} -> union(Base, <<"offline_access">>);
        {_, false} -> Base
    end.

%% How albedo is known to the authorization server, in the spec's order
%% (2026-07-28 basic/authorization/client-registration): a client the user
%% configured for this server, then Dynamic Client Registration. Client ID
%% Metadata Documents come between them in the spec, but they need an https
%% URL albedo can host the document at, and a local daemon has none.
client(Home, Name, Metadata) ->
    case configured_client(Home, Name) of
        {ok, Client} ->
            Client;
        none ->
            case maps:get(<<"registration_endpoint">>, Metadata, null) of
                Endpoint when is_binary(Endpoint) -> {register, Endpoint};
                _ ->
                    fail(
                        <<"the authorization server offers no client registration; configure a client id for this server">>
                    )
            end
    end.

configured_client(Home, Name) ->
    case albedo_credentials:mcp(Home) of
        {ok, #{Name := #{<<"oauthClient">> := #{<<"clientId">> := Id} = Client}}} when
            is_binary(Id), Id =/= <<>>
        ->
            {ok, {configured, Id, maps:get(<<"clientSecret">>, Client, null)}};
        _ ->
            none
    end.

%% The authorize URL for one grant, registering albedo first when the
%% authorization server has no client for this redirect yet.
authorize(
    #{metadata := Metadata, resource := Resource, scope := Scope} = Plan,
    {grant, Redirect, State, _, Challenge, _}
) ->
    try
        {Id, _, _} = registered(Plan, Redirect),
        Query =
            [
                {<<"response_type">>, <<"code">>},
                {<<"client_id">>, Id},
                {<<"redirect_uri">>, Redirect},
                {<<"code_challenge">>, Challenge},
                {<<"code_challenge_method">>, <<"S256">>},
                {<<"state">>, State},
                {<<"resource">>, Resource}
            ] ++
                [{<<"scope">>, Scope} || is_binary(Scope)],
        Endpoint = maps:get(<<"authorization_endpoint">>, Metadata),
        Separator =
            case binary:match(Endpoint, <<"?">>) of
                nomatch -> <<"?">>;
                _ -> <<"&">>
            end,
        {ok, <<Endpoint/binary, Separator/binary, (uri_string:compose_query(Query))/binary>>}
    catch
        throw:{mcp_oauth, Reason} -> {error, Reason};
        _:_ -> {error, <<"could not start the sign-in">>}
    end.

%% {ClientId, Secret, AuthMethod}: the configured client, a registration this
%% authorization server issued for `Redirect`, or a new one (RFC 7591), kept
%% per issuer so another authorization server never sees it.
registered(#{client := {configured, Id, Secret}}, _) ->
    {Id, Secret,
        case Secret of
            null -> <<"none">>;
            _ -> <<"client_secret_basic">>
        end};
registered(
    #{client := {register, Endpoint}, home := Home, name := Name, url := Url, issuer := Issuer} =
        Plan,
    Redirect
) ->
    Saved =
        case record(Home, Name, Url) of
            #{<<"registration">> := #{<<"issuer">> := Issuer, <<"redirectUri">> := Redirect} = R} ->
                R;
            _ ->
                none
        end,
    case Saved of
        #{<<"clientId">> := Id} = R2 ->
            {Id, maps:get(<<"clientSecret">>, R2, null),
                maps:get(<<"authMethod">>, R2, <<"none">>)};
        none ->
            Request = #{
                <<"client_name">> => <<"albedo">>,
                <<"redirect_uris">> => [Redirect],
                <<"grant_types">> => [<<"authorization_code">>, <<"refresh_token">>],
                <<"response_types">> => [<<"code">>],
                <<"token_endpoint_auth_method">> => <<"none">>,
                <<"application_type">> => <<"native">>
            },
            Body = iolist_to_binary(
                json:encode(
                    case maps:get(scope, Plan) of
                        Scope when is_binary(Scope) -> Request#{<<"scope">> => Scope};
                        _ -> Request
                    end
                )
            ),
            case fetch_json(post, Endpoint, [], {<<"application/json">>, Body}) of
                {ok, Status, #{<<"client_id">> := Id} = Answer} when
                    Status =:= 200; Status =:= 201
                ->
                    Secret =
                        case maps:get(<<"client_secret">>, Answer, null) of
                            S when is_binary(S) -> S;
                            _ -> null
                        end,
                    Method =
                        case maps:get(<<"token_endpoint_auth_method">>, Answer, null) of
                            M when is_binary(M) -> M;
                            _ when Secret =:= null -> <<"none">>;
                            _ -> <<"client_secret_basic">>
                        end,
                    Registration = #{
                        <<"issuer">> => Issuer,
                        <<"redirectUri">> => Redirect,
                        <<"clientId">> => Id,
                        <<"clientSecret">> => Secret,
                        <<"authMethod">> => Method
                    },
                    update(Home, Name, Url, fun(Current) ->
                        Current#{<<"registration">> => Registration}
                    end),
                    {Id, Secret, Method};
                {ok, Status, Answer} ->
                    fail(described(<<"client registration">>, Status, Answer));
                {error, Reason} ->
                    fail(Reason)
            end
    end.

%% Trades the authorization code for tokens and returns the credential the
%% sign-in stores. An `iss` in the response must be the issuer albedo asked
%% (RFC 9207 section 2.4), and one the server promised must be there.
exchange(
    #{metadata := Metadata, issuer := Issuer, resource := Resource, scope := Scope} = Plan,
    {grant, Redirect, _, Verifier, _, _},
    Code,
    Iss
) ->
    try
        Promised =
            maps:get(<<"authorization_response_iss_parameter_supported">>, Metadata, false) =:=
                true,
        case {Iss, Promised} of
            {{some, Issuer}, _} -> ok;
            {{some, _}, _} -> fail(<<"the authorization response came from another issuer">>);
            {none, true} -> fail(<<"the authorization response did not name its issuer">>);
            {none, false} -> ok
        end,
        {Id, Secret, Method} = registered(Plan, Redirect),
        Client = #{
            <<"tokenEndpoint">> => maps:get(<<"token_endpoint">>, Metadata),
            <<"clientId">> => Id,
            <<"clientSecret">> => Secret,
            <<"authMethod">> => Method
        },
        Form = [
            {<<"grant_type">>, <<"authorization_code">>},
            {<<"code">>, Code},
            {<<"redirect_uri">>, Redirect},
            {<<"code_verifier">>, Verifier},
            {<<"resource">>, Resource}
        ],
        case token_request(Client, Form) of
            {ok, Tokens} ->
                Base = Client#{
                    <<"issuer">> => Issuer,
                    <<"resource">> => maps:get(url, Plan),
                    <<"resourceParameter">> => Resource,
                    <<"resourceMetadata">> => maps:get(metadata_url, Plan)
                },
                {ok, with_tokens(Base, Tokens, Scope)};
            {refused, Reason} ->
                fail(Reason);
            {error, Reason} ->
                fail(Reason)
        end
    catch
        throw:{mcp_oauth, Failure} -> {error, Failure};
        _:_ -> {error, <<"could not finish the sign-in">>}
    end.

%% A credential with the token response folded in: the access token, a new
%% refresh token or the old one, when it expires, the granted scope, and the
%% account a token names, for "signed in as".
with_tokens(Record, Tokens, Requested) ->
    Expires =
        case maps:get(<<"expires_in">>, Tokens, null) of
            Seconds when is_integer(Seconds), Seconds > 0 -> now_ms() + Seconds * 1000;
            _ -> null
        end,
    Refresh =
        case maps:get(<<"refresh_token">>, Tokens, null) of
            R when is_binary(R) -> R;
            _ -> maps:get(<<"refresh">>, Record, null)
        end,
    Granted =
        case maps:get(<<"scope">>, Tokens, null) of
            S when is_binary(S) -> S;
            _ -> Requested
        end,
    Label = account_label(
        Tokens, maps:get(<<"label">>, Record, null), maps:get(<<"issuer">>, Record, <<>>)
    ),
    maps:without([<<"reason">>, <<"stepUp">>], Record#{
        <<"state">> => <<"signed_in">>,
        <<"access">> => maps:get(<<"access_token">>, Tokens),
        <<"refresh">> => Refresh,
        <<"expires">> => Expires,
        <<"scope">> => Granted,
        <<"label">> => Label
    }).

account_label(Tokens, Previous, Issuer) ->
    Claims = [
        C
     || Key <- [<<"id_token">>, <<"access_token">>],
        Token <- [maps:get(Key, Tokens, null)],
        C <- [jwt_claims(Token)],
        is_map(C)
    ],
    Named = [
        V
     || C <- Claims,
        Key <- [<<"email">>, <<"preferred_username">>, <<"name">>, <<"sub">>],
        V <- [maps:get(Key, C, null)],
        is_binary(V),
        V =/= <<>>
    ],
    case {Named, Previous} of
        {[Name | _], _} ->
            bounded(Name, 256);
        {[], P} when is_binary(P) -> P;
        _ ->
            case uri_string:parse(Issuer) of
                #{host := Host} -> Host;
                _ -> Issuer
            end
    end.

jwt_claims(Token) when is_binary(Token) ->
    case binary:split(Token, <<".">>, [global]) of
        [_, Payload, _] ->
            try
                json:decode(base64:decode(Payload, #{mode => urlsafe, padding => false}))
            catch
                _:_ -> none
            end;
        _ ->
            none
    end;
jwt_claims(_) ->
    none.

%% The account a stored credential names: one per server, so a new sign-in
%% replaces the last.
account(Name, Credential) ->
    Label =
        case maps:get(<<"label">>, Credential, null) of
            L when is_binary(L) -> L;
            _ -> Name
        end,
    {account, <<"mcp:", Name/binary>>, Label, <<"MCP server ", Name/binary>>, false}.

%% Creds with this server's signed-in credential in place, keeping the
%% registration an earlier sign-in made; the sign-in service calls it under the lock.
signed_in(Creds, Name, Credential) ->
    Servers = albedo_settings_store:object(<<"mcp">>, Creds),
    Secrets = maps:get(Name, Servers, #{}),
    Previous =
        case maps:get(<<"oauth">>, Secrets, #{}) of
            P when is_map(P) -> P;
            _ -> #{}
        end,
    Kept = maps:with([<<"registration">>, <<"challengeScope">>], Previous),
    Creds#{<<"mcp">> => Servers#{Name => Secrets#{<<"oauth">> => maps:merge(Kept, Credential)}}}.

%% ---- token endpoint -----------------------------------------------------

%% {ok, Tokens}, {refused, Reason} when the authorization server answered
%% with an OAuth error, or {error, Reason} when it could not be asked.
token_request(#{<<"tokenEndpoint">> := Endpoint, <<"clientId">> := Id} = Client, Form0) ->
    Secret = maps:get(<<"clientSecret">>, Client, null),
    {Form, Headers} =
        case {maps:get(<<"authMethod">>, Client, <<"none">>), Secret} of
            {<<"client_secret_basic">>, S} when is_binary(S) ->
                Basic = base64:encode(<<(form_encode(Id))/binary, ":", (form_encode(S))/binary>>),
                {Form0, [{<<"authorization">>, <<"Basic ", Basic/binary>>}]};
            {<<"client_secret_post">>, S} when is_binary(S) ->
                {Form0 ++ [{<<"client_id">>, Id}, {<<"client_secret">>, S}], []};
            _ ->
                {Form0 ++ [{<<"client_id">>, Id}], []}
        end,
    Body = uri_string:compose_query(Form),
    case fetch_json(post, Endpoint, Headers, {<<"application/x-www-form-urlencoded">>, Body}) of
        {ok, 200, #{<<"access_token">> := Access} = Tokens} when is_binary(Access) ->
            case string:lowercase(maps:get(<<"token_type">>, Tokens, <<"bearer">>)) of
                <<"bearer">> -> {ok, Tokens};
                _ -> {refused, <<"the authorization server issued a token albedo cannot send">>}
            end;
        {ok, Status, Answer} when Status >= 400, Status < 500 ->
            {refused, described(<<"the token request">>, Status, Answer)};
        {ok, Status, Answer} ->
            {error, described(<<"the token request">>, Status, Answer)};
        {error, Reason} ->
            {error, Reason}
    end.

%% A client id or secret as application/x-www-form-urlencoded, which HTTP
%% Basic carries for OAuth (RFC 6749 section 2.3.1).
form_encode(Value) -> iolist_to_binary(uri_string:compose_query([{Value, true}])).

described(What, _, #{<<"error">> := Error} = Answer) when is_binary(Error) ->
    Detail =
        case maps:get(<<"error_description">>, Answer, null) of
            D when is_binary(D) -> <<": ", (bounded(D, 512))/binary>>;
            _ -> <<>>
        end,
    <<What/binary, " was refused (", Error/binary, Detail/binary, ")">>;
described(What, Status, _) ->
    <<What/binary, " failed with HTTP ", (integer_to_binary(Status))/binary>>.

fetch_json(Method, Url, Headers, Body) ->
    case
        albedo_http:request(
            Method,
            Url,
            [{<<"accept">>, <<"application/json">>} | Headers],
            Body,
            ?FETCH_MS,
            ?FETCH_MS
        )
    of
        {ok, {Status, _, Response}} when byte_size(Response) =< ?MAX_BODY ->
            Decoded =
                try
                    json:decode(Response)
                catch
                    _:_ -> none
                end,
            {ok, Status, Decoded};
        {ok, _} ->
            {error, <<"the answer was too large">>};
        _ ->
            Host =
                case uri_string:parse(Url) of
                    #{host := H} -> H;
                    _ -> Url
                end,
            {error, <<"could not reach ", Host/binary>>}
    end.

%% ---- creds.json ---------------------------------------------------------

%% This server's sign-in record when it belongs to `Url`, else none.
record(Home, Name, Url) ->
    case albedo_credentials:mcp(Home) of
        {ok, #{Name := #{<<"oauth">> := #{<<"resource">> := Url} = Record}}} -> Record;
        _ -> none
    end.

%% Replaces this server's record with `Change(Current)` under the settings
%% lock; a record for another URL is started afresh.
update(Home, Name, Url, Change) ->
    albedo_settings_store:with_lock(Home, fun() ->
        albedo_settings_store:guarded(fun() ->
            Creds = albedo_settings_store:read(Home, <<"creds.json">>),
            Servers = albedo_settings_store:object(<<"mcp">>, Creds),
            Secrets = maps:get(Name, Servers, #{}),
            Current =
                case maps:get(<<"oauth">>, Secrets, null) of
                    #{<<"resource">> := Url} = R -> R;
                    _ -> #{<<"resource">> => Url, <<"state">> => <<"needs_sign_in">>}
                end,
            Next = Change(Current),
            case Next =:= Current of
                true ->
                    ok;
                false ->
                    albedo_settings_store:commit_group(
                        Home,
                        #{
                            <<"creds.json">> => Creds#{
                                <<"mcp">> => Servers#{Name => Secrets#{<<"oauth">> => Next}}
                            }
                        }
                    )
            end,
            {ok, nil}
        end)
    end).

fail(Reason) -> throw({mcp_oauth, Reason}).

bounded(Text, Max) ->
    unicode:characters_to_binary(lists:sublist(unicode:characters_to_list(Text), Max)).

now_ms() -> erlang:system_time(millisecond).
