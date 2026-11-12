-module(albedo_device_flow).
%% RFC 8628 device authorization, as every client of it runs it: ask for a
%% code, show it, poll the token endpoint until the person approves, and hand
%% the token response to the provider's own credential builder.
%%
%% A provider describes its flow with albedo/harness/sdk/oauth.DeviceFlow;
%% oauth.device_start encodes the request bodies and calls start/1 here.
%% GitHub Copilot and OpenCode Go both use it.
%%
%% The token response is passed on whole, because providers disagree about what
%% matters in it: GitHub's account needs the access token, OpenCode Go's needs
%% its rotating refresh token and the organization it was granted.

-export([start/1]).

-define(DEFAULT_EXPIRES_S, 900).
-define(DEFAULT_INTERVAL_S, 5).
-define(SLOW_DOWN_MS, 5000).

%% The argument is oauth.gleam's NativeDeviceFlow record, field for field:
%%
%%   server        base url of the authorization server
%%   code_path     path answering the device-code request
%%   token_path    path answering each poll
%%   code_body     {ContentType, Body} of the device-code request
%%   token_body    fun(DeviceCode) -> {ContentType, Body} of each poll
%%   headers       [{Name, Value}] sent on every request
%%   progress      the text a waiting sign-in reports
%%   instructions  fun(UserCode, VerificationUrl) -> binary()
%%   credential    fun(TokenResponse) -> {ok, map()} | {error, binary()}
start(
    {native_device_flow, Server, CodePath, TokenPath, CodeBody, TokenBody, Headers, Progress,
        Instructions, Credential}
) ->
    run(#{
        server => Server,
        code_path => CodePath,
        token_path => TokenPath,
        code_body => CodeBody,
        token_body => TokenBody,
        headers => Headers,
        progress => Progress,
        instructions => Instructions,
        credential => Credential
    }).

run(Spec) ->
    Server = trim(maps:get(server, Spec)),
    case request(Spec, maps:get(code_path, Spec), maps:get(code_body, Spec)) of
        {ok, 200, Response} ->
            case decode(Response) of
                #{
                    <<"device_code">> := <<_, _/binary>> = DeviceCode,
                    <<"user_code">> := <<_, _/binary>> = UserCode
                } = Started ->
                    ExpiresIn = positive_int(
                        maps:get(
                            <<"expires_in">>,
                            Started,
                            ?DEFAULT_EXPIRES_S
                        ),
                        ?DEFAULT_EXPIRES_S
                    ),
                    Interval =
                        positive_int(
                            maps:get(
                                <<"interval">>,
                                Started,
                                ?DEFAULT_INTERVAL_S
                            ),
                            ?DEFAULT_INTERVAL_S
                        ) * 1000,
                    Deadline = erlang:system_time(millisecond) + ExpiresIn * 1000,
                    Url = verification_url(Started, Server),
                    Instructions = (maps:get(instructions, Spec))(UserCode, Url),
                    Complete = fun(Progress) ->
                        poll(Spec, DeviceCode, Interval, Deadline, Progress)
                    end,
                    {ok, {Url, Instructions, Complete}};
                _ ->
                    {error, <<"The device authorization response was incomplete.">>}
            end;
        {ok, Status, Response} ->
            {error, albedo_http:failure(<<"Device authorization">>, Status, Response)};
        {error, Reason} ->
            {error, Reason}
    end.

%% The server's own verification url when it sends one, else its host with the
%% path it named.
verification_url(Started, Server) ->
    case optional(maps:get(<<"verification_uri_complete">>, Started, <<>>)) of
        <<>> ->
            case optional(maps:get(<<"verification_uri">>, Started, <<>>)) of
                <<>> -> Server;
                Relative -> absolute(Relative, Server)
            end;
        Url ->
            absolute(Url, Server)
    end.

absolute(Url, Server) ->
    case uri_string:parse(Url) of
        #{scheme := Scheme, host := Host} when
            (Scheme =:= <<"http">> orelse Scheme =:= <<"https">>), Host =/= <<>>
        ->
            Url;
        _ ->
            case {uri_string:parse(Server), uri_string:parse(Url)} of
                {#{scheme := Scheme, host := Host} = Base, Rel} when
                    (Scheme =:= <<"http">> orelse Scheme =:= <<"https">>), Host =/= <<>>
                ->
                    join_base(Base, Rel);
                _ ->
                    Server
            end
    end.

join_base(Base, Rel) ->
    Scheme = maps:get(scheme, Base),
    Host = maps:get(host, Base),
    Port =
        case maps:find(port, Base) of
            {ok, Number} when is_integer(Number) -> [":", integer_to_binary(Number)];
            _ -> []
        end,
    BasePath = maps:get(path, Base, <<>>),
    RelPath = maps:get(path, Rel, <<>>),
    Path =
        case RelPath of
            <<"/", _/binary>> ->
                RelPath;
            <<>> ->
                BasePath;
            _ ->
                <<BasePath/binary, "/", RelPath/binary>>
        end,
    Query =
        case maps:find(query, Rel) of
            {ok, Value} when is_binary(Value), Value =/= <<>> -> ["?", Value];
            _ -> []
        end,
    iolist_to_binary([Scheme, "://", Host, Port, Path, Query]).

%% Poll until the person approves. GitHub answers 200 with an error code; RFC
%% 8628 servers answer 400 or 428 with one. Both are readable here.
poll(Spec, DeviceCode, IntervalMs, Deadline, Progress) ->
    case erlang:system_time(millisecond) >= Deadline of
        true ->
            {error, <<"The device code expired; start the sign-in again.">>};
        false ->
            Progress(maps:get(progress, Spec)),
            receive
                {input, _} -> ok
            after IntervalMs -> ok
            end,
            Body = (maps:get(token_body, Spec))(DeviceCode),
            case request(Spec, maps:get(token_path, Spec), Body) of
                {ok, 200, Response} ->
                    answered(Spec, Response, DeviceCode, IntervalMs, Deadline, Progress);
                {ok, Status, Response} when Status =:= 400; Status =:= 428 ->
                    answered(
                        Spec,
                        Response,
                        DeviceCode,
                        IntervalMs,
                        Deadline,
                        Progress,
                        Status
                    );
                {ok, Status, Response} ->
                    {error, albedo_http:failure(<<"Device token exchange">>, Status, Response)};
                {error, Reason} ->
                    {error, Reason}
            end
    end.

answered(Spec, Response, DeviceCode, IntervalMs, Deadline, Progress) ->
    answered(Spec, Response, DeviceCode, IntervalMs, Deadline, Progress, 200).

%% `Status` is what the poll answered with: an RFC 8628 server reports its
%% pending and refused states in this body while answering 400 or 428, so an
%% error the body does not name is the exchange's failure at that status.
answered(Spec, Response, DeviceCode, IntervalMs, Deadline, Progress, Status) ->
    case decode(Response) of
        #{<<"access_token">> := <<_, _/binary>>} = Token ->
            (maps:get(credential, Spec))(Token);
        #{<<"error">> := <<"authorization_pending">>} ->
            poll(Spec, DeviceCode, IntervalMs, Deadline, Progress);
        #{<<"error">> := <<"slow_down">>} = Slow ->
            Next = positive_int(maps:get(<<"interval">>, Slow, 0), 0),
            Wait =
                case Next of
                    0 -> IntervalMs + ?SLOW_DOWN_MS;
                    Seconds -> max(Seconds * 1000, IntervalMs + ?SLOW_DOWN_MS)
                end,
            poll(Spec, DeviceCode, Wait, Deadline, Progress);
        #{<<"error">> := <<"expired_token">>} ->
            {error, <<"The device code expired; start the sign-in again.">>};
        #{<<"error">> := <<"access_denied">>} ->
            {error, <<"The authorization was denied.">>};
        #{<<"error">> := Error} when is_binary(Error) ->
            {error, <<"The authorization failed: ", Error/binary>>};
        _ when Status =:= 400; Status =:= 428 ->
            {error, albedo_http:failure(<<"Device token exchange">>, Status, Response)};
        _ ->
            {error, <<"The device token response was incomplete.">>}
    end.

request(Spec, Path, Body) ->
    Url = <<(trim(maps:get(server, Spec)))/binary, (Path)/binary>>,
    albedo_http:fetch(post, Url, maps:get(headers, Spec), Body).

trim(Url) ->
    string:trim(binary(Url), trailing, "/").

decode(Body) ->
    try
        json:decode(iolist_to_binary(Body))
    catch
        _:_ -> invalid
    end.

positive_int(Value, _) when is_integer(Value), Value > 0 -> Value;
positive_int(Value, _) when is_float(Value), Value > 0 -> round(Value);
positive_int(_, Default) -> Default.

optional(Value) when is_binary(Value), Value =/= <<>> -> Value;
optional(_) -> <<>>.

binary(Value) when is_list(Value) -> unicode:characters_to_binary(Value);
binary(Value) when is_binary(Value) -> Value.
