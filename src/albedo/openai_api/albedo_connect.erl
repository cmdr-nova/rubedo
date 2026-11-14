-module(albedo_connect).
-export([
    with_coordinator/1,
    start/6,
    receive_event/2,
    adopt/4,
    cleanup/1,
    publish/3,
    families/1,
    is_timeout/1,
    is_missing_family/1
]).

%% Only the coordinator receives attempt messages. A guardian ends it when the
%% caller dies, including while it is inside a socket ownership operation.
with_coordinator(Run) ->
    Caller = self(),
    Reference = make_ref(),
    {Coordinator, Monitor} = spawn_monitor(fun() ->
        process_flag(trap_exit, true),
        Context = {Caller, Reference},
        put(attempts, []),
        put(reported, []),
        put(sockets, []),
        try Run(Context) of
            Result ->
                cleanup(Context),
                close_retained(),
                Caller ! {Reference, Result},
                receive
                    {Reference, acknowledged} -> ok
                end
        after
            cleanup(Context),
            close_retained()
        end
    end),
    spawn(fun() -> guard(Caller, Coordinator) end),
    await_result(Coordinator, Monitor, Reference, none).

await_result(Coordinator, Monitor, Reference, Published) ->
    receive
        {Reference, publishing, Socket} ->
            await_result(Coordinator, Monitor, Reference, {some, Socket});
        {Reference, Result} ->
            Coordinator ! {Reference, acknowledged},
            receive
                {'DOWN', Monitor, process, Coordinator, _} -> ok
            end,
            case Result of
                {error, _} -> close_published(Published);
                {ok, _} -> ok
            end,
            Result;
        {'DOWN', Monitor, process, Coordinator, Reason} ->
            close_published(Published),
            {error, {connection_failed, {connector_exit, Reason}}}
    end.

close_published(none) -> ok;
close_published({some, Socket}) -> close_socket(Socket).

guard(Caller, Coordinator) ->
    CallerMonitor = monitor(process, Caller),
    CoordinatorMonitor = monitor(process, Coordinator),
    receive
        {'DOWN', CallerMonitor, process, Caller, _} -> exit(Coordinator, kill);
        {'DOWN', CoordinatorMonitor, process, Coordinator, _} -> ok
    end.

families(Host) ->
    case inet:parse_address(binary_to_list(Host)) of
        {ok, Address} when tuple_size(Address) =:= 4 -> [ipv4];
        {ok, _} -> [ipv6];
        {error, _} -> [ipv4, ipv6]
    end.

start(Context, Endpoint, Family, Options, TlsOptions, Deadline) ->
    start_attempt(Context, Endpoint, Family, Options, TlsOptions, Deadline).

start_attempt({_Caller, Reference}, Endpoint, Family, Options, TlsOptions, Deadline) ->
    Coordinator = self(),
    {Worker, Monitor} = spawn_opt(
        fun() ->
            Result = dial(Endpoint, Family, Options, TlsOptions, Deadline),
            case Result of
                {ok, Socket} ->
                    Coordinator ! {Reference, ready, self(), Socket},
                    receive
                        {Reference, adopt} ->
                            Transfer = controlling_process(Socket, Coordinator),
                            Coordinator ! {Reference, transferred, self(), Transfer},
                            case Transfer of
                                ok -> ok;
                                {error, _} -> close_socket(Socket)
                            end
                    end;
                {error, {tls_failure, Reason}} ->
                    Coordinator ! {Reference, failed, self(), verifying_tls, Reason};
                {error, Reason} ->
                    Coordinator ! {Reference, failed, self(), connecting, Reason}
            end
        end,
        [link, monitor]
    ),
    Attempt = {Worker, Monitor},
    put(attempts, [Attempt | get(attempts)]),
    Attempt.

receive_event(Context, Remaining) ->
    receive_before(Context, erlang:monotonic_time(millisecond) + Remaining).

receive_before({_Caller, Reference} = Context, Deadline) ->
    receive
        {Reference, ready, Worker, Socket} ->
            {ready, attempt(Worker), Socket};
        {Reference, failed, Worker, Phase, Reason} ->
            put(reported, [Worker | get(reported)]),
            {failed, attempt(Worker), Phase, Reason};
        {'DOWN', Monitor, process, Worker, Reason} ->
            Attempts = get(attempts),
            put(attempts, lists:delete({Worker, Monitor}, Attempts)),
            case
                lists:member({Worker, Monitor}, Attempts) andalso
                    not lists:member(Worker, get(reported))
            of
                true -> {failed, {Worker, Monitor}, connecting, {attempt_exit, Reason}};
                false -> receive_before(Context, Deadline)
            end;
        {'EXIT', _, _} ->
            receive_before(Context, Deadline)
    after remaining(Deadline) -> wait_expired
    end.

attempt(Worker) -> lists:keyfind(Worker, 1, get(attempts)).

adopt({_Caller, Reference}, {Worker, Monitor} = Attempt, Socket, Deadline) ->
    Worker ! {Reference, adopt},
    receive
        {Reference, transferred, Worker, ok} ->
            put(sockets, [Socket | get(sockets)]),
            case remaining(Deadline) of
                0 -> {error, timeout};
                _ -> {ok, Socket}
            end;
        {Reference, transferred, Worker, {error, Reason}} ->
            {error, Reason};
        {'DOWN', Monitor, process, Worker, Reason} ->
            put(attempts, lists:delete(Attempt, get(attempts))),
            {error, {attempt_exit, Reason}}
    after remaining(Deadline) -> {error, timeout}
    end.

%% DOWN is an ordering barrier: every earlier message from that worker has
%% arrived before its monitor notification, so draining cannot miss a reply.
cleanup({_Caller, Reference}) ->
    Attempts = get(attempts),
    [exit(Worker, kill) || {Worker, _} <- Attempts],
    [
        receive
            {'DOWN', Monitor, process, Worker, _} -> ok
        end
     || {Worker, Monitor} <- Attempts
    ],
    put(attempts, []),
    drain(Reference),
    ok.

drain(Reference) ->
    receive
        {Reference, _, _, _} -> drain(Reference);
        {Reference, _, _, _, _} -> drain(Reference);
        {'EXIT', _, _} -> drain(Reference)
    after 0 -> ok
    end.

publish({Caller, Reference}, Socket, Deadline) ->
    case remaining(Deadline) of
        0 ->
            {error, timeout};
        _ ->
            %% Announce before transfer so caller can close the socket even
            %% if the coordinator dies before publishing its terminal result.
            Caller ! {Reference, publishing, Socket},
            case controlling_process(Socket, Caller) of
                ok ->
                    put(sockets, lists:delete(Socket, get(sockets))),
                    case remaining(Deadline) of
                        0 ->
                            close_socket(Socket),
                            {error, timeout};
                        _ ->
                            {ok, Socket}
                    end;
                {error, Reason} ->
                    {error, Reason}
            end
    end.

close_retained() ->
    [close_socket(Socket) || Socket <- get(sockets)],
    put(sockets, []).

remaining(Deadline) -> max(0, Deadline - erlang:monotonic_time(millisecond)).

is_timeout(timeout) -> true;
is_timeout(_) -> false.

is_missing_family(Reason) ->
    lists:member(Reason, [nxdomain, eafnosupport, enetunreach, eaddrnotavail, einval]).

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
            {error, timeout};
        Timeout ->
            case gen_tcp:connect(Address, Port, [NativeFamily | Options], Timeout) of
                {ok, Tcp} ->
                    mark_bulk(Tcp, NativeFamily),
                    case Transport of
                        tcp ->
                            {ok, {tcp, Tcp}};
                        tls ->
                            case upgrade(Tcp, Address, TlsOptions, Deadline) of
                                {error, Reason} -> {error, {tls_failure, Reason}};
                                Success -> Success
                            end
                    end;
                {error, _} = Error ->
                    Error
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

controlling_process({tcp, Socket}, Owner) -> gen_tcp:controlling_process(Socket, Owner);
controlling_process({tls, Socket}, Owner) -> ssl:controlling_process(Socket, Owner).

close_socket({tcp, Socket}) -> gen_tcp:close(Socket);
close_socket({tls, Socket}) -> ssl:close(Socket).
