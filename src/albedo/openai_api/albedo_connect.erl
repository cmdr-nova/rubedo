-module(albedo_connect).

%% Socket and TLS calls for connect.gleam, which owns the attempt and
%% coordinator processes and the selection policy. These stay Erlang because
%% gen_tcp and ssl have no Gleam binding here, and a dial's options mix atoms,
%% tuples, and raw socket options the caller builds for these calls.
-export([dial/5, upgrade/4, controlling_process/2, close_socket/1]).

%% {ok, {tcp | tls, Socket}}, or {error, {Phase, Reason}} where Phase names
%% connect.gleam's phase: connecting or verifying_tls.
dial({endpoint, Transport, Host, Port}, Family, Options, TlsOptions, Deadline) ->
    Name = binary_to_list(Host),
    Address =
        case inet:parse_address(Name) of
            {ok, IP} -> IP;
            _ -> Name
        end,
    NativeFamily =
        case Family of
            ipv4 -> inet;
            ipv6 -> inet6
        end,
    case remaining(Deadline) of
        0 ->
            {error, {connecting, timeout}};
        Timeout ->
            case gen_tcp:connect(Address, Port, [NativeFamily | Options], Timeout) of
                {ok, Tcp} ->
                    mark_bulk(Tcp, NativeFamily),
                    case Transport of
                        tcp ->
                            {ok, {tcp, Tcp}};
                        tls ->
                            case upgrade(Tcp, Address, TlsOptions, Deadline) of
                                {error, Reason} -> {error, {verifying_tls, Reason}};
                                Success -> Success
                            end
                    end;
                {error, Reason} ->
                    {error, {connecting, Reason}}
            end
    end.

%% Marks the connection DSCP CS1 (bulk), so routers that queue by DSCP and
%% Wi-Fi's background access category send games and calls ahead of a
%% multi-megabyte request upload. A platform that refuses the option leaves the
%% connection unmarked.
mark_bulk(Tcp, inet) ->
    _ = inet:setopts(Tcp, [{tos, 32}]),
    ok;
mark_bulk(Tcp, inet6) ->
    _ = inet:setopts(Tcp, [{tclass, 32}]),
    ok.

upgrade(Tcp, Address, TlsOptions, Deadline) ->
    Options =
        case is_tuple(Address) of
            true ->
                [
                    {server_name_indication, disable}
                    | proplists:delete(server_name_indication, TlsOptions)
                ];
            false ->
                TlsOptions
        end,
    case remaining(Deadline) of
        0 ->
            gen_tcp:close(Tcp),
            {error, timeout};
        Timeout ->
            case ssl:connect(Tcp, Options, Timeout) of
                {ok, Tls} ->
                    verify_ip(Tls, Address);
                {error, _} = Error ->
                    gen_tcp:close(Tcp),
                    Error
            end
    end.

verify_ip(Tls, Address) when is_tuple(Address) ->
    case ssl:peercert(Tls) of
        {ok, Certificate} ->
            case public_key:pkix_verify_hostname(Certificate, [{ip, Address}]) of
                true ->
                    {ok, {tls, Tls}};
                false ->
                    ssl:close(Tls),
                    {error, {tls_alert, {bad_certificate, "IP address mismatch"}}}
            end;
        {error, _} = Error ->
            ssl:close(Tls),
            Error
    end;
verify_ip(Tls, _Host) ->
    {ok, {tls, Tls}}.

remaining(Deadline) -> max(0, Deadline - erlang:monotonic_time(millisecond)).

controlling_process({tcp, Socket}, Owner) ->
    result(gen_tcp:controlling_process(Socket, Owner));
controlling_process({tls, Socket}, Owner) ->
    result(ssl:controlling_process(Socket, Owner)).

result(ok) -> {ok, nil};
result({error, _} = Error) -> Error.

close_socket({tcp, Socket}) ->
    gen_tcp:close(Socket),
    nil;
close_socket({tls, Socket}) ->
    _ = ssl:close(Socket),
    nil.
