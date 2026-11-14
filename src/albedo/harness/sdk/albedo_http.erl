-module(albedo_http).
%% One httpc front door for provider transports: inets/ssl started per call,
%% verified TLS with SNI derived from the URL for https, plain for http.
%% Callers keep their own status matching and error strings.
%%
%% httpc reaches a host over IPv4 only unless told otherwise, so a name that
%% resolves to IPv6 alone fails with nxdomain. started/0 sets inet6fb4: IPv6
%% first, IPv4 when that fails. Streaming requests race both families in
%% albedo_openai_transport instead.

-export([
    get_body/4,
    get_body_no_redirect/4,
    get_response/4,
    post_body/6,
    get/4,
    post/6,
    request/6,
    request_sdk/6,
    fetch/4,
    failure/3,
    locations/2
]).

get(Url, Headers, Timeout, Connect) ->
    request(get, Url, Headers, none, Timeout, Connect).

post(Url, Headers, Type, Body, Timeout, Connect) ->
    request(post, Url, Headers, {Type, Body}, Timeout, Connect).

get_body(Url, Headers, Timeout, Connect) ->
    body_response(get(Url, Headers, Timeout, Connect)).

get_body_no_redirect(Url, Headers, Timeout, Connect) ->
    body_response(request(get, Url, Headers, none, Timeout, Connect, [{autoredirect, false}])).

get_response(Url, Headers, Timeout, Connect) ->
    case get(Url, Headers, Timeout, Connect) of
        {ok, {Status, ResponseHeaders, Body}} ->
            {ok,
                {Status,
                    [
                        {unicode:characters_to_binary(K), unicode:characters_to_binary(V)}
                     || {K, V} <- ResponseHeaders
                    ],
                    Body}};
        Error ->
            body_response(Error)
    end.

post_body(Url, Headers, Type, Body, Timeout, Connect) ->
    body_response(post(Url, Headers, Type, Body, Timeout, Connect)).

body_response({ok, {Status, _, Body}}) ->
    {ok, {Status, Body}};
body_response({error, Reason}) ->
    {error, iolist_to_binary(io_lib:format("could not reach endpoint: ~p", [Reason]))}.

request(Method, Url, Headers, Body, Timeout, Connect) ->
    request(Method, Url, Headers, Body, Timeout, Connect, []).

request(Method, Url, Headers, Body, Timeout, Connect, ExtraOptions) ->
    started(),
    UrlText = unicode:characters_to_list(Url),
    FormattedHeaders = [{to_list(K), to_list(V)} || {K, V} <- Headers],
    Request =
        case Body of
            none -> {UrlText, FormattedHeaders};
            {Type, Payload} -> {UrlText, FormattedHeaders, to_list(Type), iolist_to_binary(Payload)}
        end,
    Options = [{timeout, Timeout}, {connect_timeout, Connect} | ExtraOptions ++ transport(UrlText)],
    case httpc:request(Method, Request, Options, [{body_format, binary}]) of
        {ok, {{_, Status, _}, ResponseHeaders, ResponseBody}} ->
            {ok, {Status, ResponseHeaders, ResponseBody}};
        Error ->
            Error
    end.

%% A sign-in or account call: {ok, Status, Body}, or an error naming the host
%% that could not be reached.
fetch(Method, Url0, Headers, Body) ->
    case request(Method, Url0, Headers, Body, 30000, 10000) of
        {ok, {Status, _, Response}} ->
            {ok, Status, Response};
        _ ->
            Url = unicode:characters_to_list(Url0),
            Host = unicode:characters_to_binary(maps:get(host, uri_string:parse(Url), "")),
            {error, <<"could not reach ", Host/binary>>}
    end.

%% What a failed call says: the first 2 KiB of the body after the status.
failure(What, Status, Body) ->
    iolist_to_binary(
        io_lib:format("~s failed (~B): ~s", [
            What, Status, binary:part(Body, 0, min(byte_size(Body), 2048))
        ])
    ).

%% Where each url redirects to, all asked at once with HEAD and not followed:
%% the url itself when it does not redirect, fails, or takes past Timeout.
locations(Urls, Timeout) ->
    started(),
    Parent = self(),
    Asks = [{spawn(fun() -> Parent ! {self(), location(Url, Timeout)} end), Url} || Url <- Urls],
    Deadline = erlang:monotonic_time(millisecond) + Timeout + 1000,
    [
        receive
            {Pid, {ok, Location}} -> Location;
            {Pid, _} -> Url
        after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
            exit(Pid, kill),
            Url
        end
     || {Pid, Url} <- Asks
    ].

location(Url, Timeout) ->
    UrlText = unicode:characters_to_list(Url),
    Options = [
        {timeout, Timeout}, {connect_timeout, Timeout}, {autoredirect, false} | transport(UrlText)
    ],
    case httpc:request(head, {UrlText, []}, Options, [{body_format, binary}]) of
        {ok, {{_, Status, _}, Headers, _}} when Status >= 300, Status < 400 ->
            case lists:keyfind("location", 1, Headers) of
                {_, Location} -> {ok, unicode:characters_to_binary(Location)};
                false -> error
            end;
        _ ->
            error
    end.

started() ->
    _ = application:ensure_all_started(inets),
    _ = application:ensure_all_started(ssl),
    ok = httpc:set_options([{ipfamily, inet6fb4}]).

transport(Url) ->
    case uri_string:parse(Url) of
        #{scheme := "https", host := Host} -> [{ssl, tls_options(Host)}];
        _ -> []
    end.

tls_options(Host) ->
    [
        {verify, verify_peer},
        {cacerts, albedo_trust:cacerts()},
        {depth, 5},
        {server_name_indication, unicode:characters_to_list(Host)},
        {customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}
    ].

to_list(V) when is_binary(V) -> unicode:characters_to_list(V);
to_list(V) -> V.

%% Typed SDK boundary: keep no body distinct from an empty payload.
request_sdk(Method, Url, Headers, Body, Timeout, Connect) ->
    case method(string:lowercase(Method)) of
        error -> {error, <<"unsupported HTTP method">>};
        {ok, Supported} -> request_supported(Supported, Url, Headers, Body, Timeout, Connect)
    end.

method(<<"get">>) -> {ok, get};
method(<<"head">>) -> {ok, head};
method(<<"post">>) -> {ok, post};
method(<<"put">>) -> {ok, put};
method(<<"patch">>) -> {ok, patch};
method(<<"delete">>) -> {ok, delete};
method(<<"options">>) -> {ok, options};
method(<<"trace">>) -> {ok, trace};
method(_) -> error.

request_supported(Method, Url, Headers, Body, Timeout, Connect) ->
    RequestBody =
        case Body of
            none -> none;
            {some, {body, Type, Payload}} -> {Type, Payload}
        end,
    case
        request(
            Method,
            Url,
            Headers,
            RequestBody,
            Timeout,
            Connect
        )
    of
        {ok, {Status, ResponseHeaders, Bytes}} ->
            {ok,
                {response, Status,
                    [
                        {unicode:characters_to_binary(K), unicode:characters_to_binary(V)}
                     || {K, V} <- ResponseHeaders
                    ],
                    Bytes}};
        {error, Reason} ->
            {error, unicode:characters_to_binary(io_lib:format("~0p", [Reason]))}
    end.
