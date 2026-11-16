-module(albedo_httpc).
%% The httpc binding behind albedo/harness/sdk/http.gleam, which owns method
%% validation, response conversion, error text, and redirect lookups. This
%% stays Erlang because httpc has no Gleam library: its request tuple and
%% option lists take character lists, and verified TLS needs the public_key
%% hostname match fun.
%%
%% Each call starts inets and ssl. https uses verified TLS with SNI from the
%% URL, and plain http has no TLS options. httpc reaches a host over IPv4 only
%% unless told otherwise, so a name that resolves to IPv6 alone fails with
%% nxdomain. started/0 sets inet6fb4: IPv6 first, IPv4 when that fails.
%% Streaming requests race both families in the albedo_http package instead.

-export([get/4, request/6, request/7]).

get(Url, Headers, Timeout, Connect) ->
    request(get, Url, Headers, none, Timeout, Connect).

%% {ok, {Status, Headers, Body}} with httpc's character-list headers, or
%% {error, Reason}. Body is none or {ContentType, Payload}.
request(Method, Url, Headers, Body, Timeout, Connect) ->
    request(Method, Url, Headers, Body, Timeout, Connect, true).

request(Method, Url, Headers, Body, Timeout, Connect, Redirect) ->
    started(),
    UrlText = unicode:characters_to_list(Url),
    FormattedHeaders = [{to_list(K), to_list(V)} || {K, V} <- Headers],
    Request =
        case Body of
            none -> {UrlText, FormattedHeaders};
            {Type, Payload} -> {UrlText, FormattedHeaders, to_list(Type), iolist_to_binary(Payload)}
        end,
    Follow =
        case Redirect of
            true -> [];
            false -> [{autoredirect, false}]
        end,
    Options = [{timeout, Timeout}, {connect_timeout, Connect} | Follow ++ transport(UrlText)],
    case httpc:request(Method, Request, Options, [{body_format, binary}]) of
        {ok, {{_, Status, _}, ResponseHeaders, ResponseBody}} ->
            {ok, {Status, ResponseHeaders, ResponseBody}};
        Error ->
            Error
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
        {cacerts, 'albedo@harness@trust':cacerts()},
        {depth, 5},
        {server_name_indication, unicode:characters_to_list(Host)},
        {customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}
    ].

to_list(V) when is_binary(V) -> unicode:characters_to_list(V);
to_list(V) -> V.
