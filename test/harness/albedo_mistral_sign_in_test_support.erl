%% A loopback stand-in for Mistral's console: answers the sign-in start with
%% fixed urls, the status poll from a script, and the exchange with a key,
%% recording every request it was sent.
-module(albedo_mistral_sign_in_test_support).
-export([
    deadline_boundary/0, start/3, requests/1, stop/1, queue_inputs/1, expires_in/1, with_server/4
]).

%% ExpiresAt is the start response's `expires_at`. PollUrlOrigin replaces the
%% console origin in the returned poll url when it is not empty. Polls are
%% {Status, Body} pairs answered in order, then pending.
start(ExpiresAt, Polls, PollUrlOrigin) ->
    {ok, Listen} = gen_tcp:listen(0, [
        binary, {ip, {127, 0, 0, 1}}, {active, false}, {reuseaddr, true}, {packet, http_bin}
    ]),
    {ok, {_, Port}} = inet:sockname(Listen),
    Base = <<"http://127.0.0.1:", (integer_to_binary(Port))/binary>>,
    Origin =
        case PollUrlOrigin of
            <<>> -> Base;
            Other -> Other
        end,
    Server = spawn(fun() -> serve(Listen, {Base, Origin, ExpiresAt}, Polls, []) end),
    ok = gen_tcp:controlling_process(Listen, Server),
    {Base, Server}.

requests(Server) ->
    Server ! {requests, self()},
    receive
        {Server, Requests} -> lists:reverse(Requests)
    after 5000 -> error(no_requests)
    end.

stop(Server) ->
    exit(Server, kill),
    nil.

queue_inputs(Count) ->
    [self() ! {input, <<>>} || _ <- lists:seq(1, Count)],
    nil.

%% An RFC 3339 time Seconds from now.
expires_in(Seconds) ->
    unicode:characters_to_binary(
        calendar:system_time_to_rfc3339(erlang:system_time(second) + Seconds, [{offset, "Z"}])
    ).

serve(Listen, Console, Polls, Seen) ->
    receive
        {requests, From} ->
            From ! {self(), Seen},
            serve(Listen, Console, Polls, Seen)
    after 0 ->
        case gen_tcp:accept(Listen, 100) of
            {ok, Socket} ->
                {Method, Path, Body} = read(Socket),
                {Status, Reply, Rest} = answer(Method, Path, Console, Polls),
                Length = integer_to_binary(byte_size(Reply)),
                ok = gen_tcp:send(Socket, [
                    <<"HTTP/1.1 ">>,
                    integer_to_binary(Status),
                    <<" X\r\n">>,
                    <<"content-type: application/json\r\nconnection: close\r\ncontent-length: ">>,
                    Length,
                    <<"\r\n\r\n">>,
                    Reply
                ]),
                gen_tcp:close(Socket),
                serve(Listen, Console, Rest, [{Method, Path, Body} | Seen]);
            {error, timeout} ->
                serve(Listen, Console, Polls, Seen)
        end
    end.

read(Socket) ->
    {ok, {http_request, Method, {abs_path, Path}, _}} = gen_tcp:recv(Socket, 0, 5000),
    Length = headers(Socket, 0),
    ok = inet:setopts(Socket, [{packet, raw}]),
    Body =
        case Length of
            0 -> <<>>;
            _ -> body(gen_tcp:recv(Socket, Length, 5000))
        end,
    {atom_to_binary(Method), Path, Body}.

body({ok, Bytes}) -> Bytes.

headers(Socket, Length) ->
    case gen_tcp:recv(Socket, 0, 5000) of
        {ok, {http_header, _, 'Content-Length', _, Value}} ->
            headers(Socket, binary_to_integer(Value));
        {ok, {http_header, _, _, _, _}} ->
            headers(Socket, Length);
        {ok, http_eoh} ->
            Length
    end.

answer(<<"POST">>, <<"/api/vibe/sign-in">>, {Base, Origin, Expires}, Polls) ->
    Started = #{
        <<"process_id">> => <<"p1">>,
        <<"sign_in_url">> => <<Base/binary, "/vibe/x">>,
        <<"poll_url">> => <<Origin/binary, "/api/vibe/poll/p1">>,
        <<"expires_at">> => Expires
    },
    {200, iolist_to_binary(json:encode(Started)), Polls};
answer(<<"GET">>, <<"/api/vibe/poll/p1">>, _, [{Status, Body} | Rest]) ->
    {Status, Body, Rest};
answer(<<"GET">>, <<"/api/vibe/poll/p1">>, _, []) ->
    {200, <<"{\"status\":\"pending\"}">>, []};
answer(<<"POST">>, <<"/api/vibe/sign-in/p1/exchange">>, _, Polls) ->
    {200, <<"{\"api_key\":\"sk-mistral-123456\"}">>, Polls};
answer(_, _, _, Polls) ->
    {404, <<"{}">>, Polls}.

with_server(Expires, Polls, Origin, Body) ->
    {Base, Server} = start(Expires, Polls, Origin),
    Monitor = monitor(process, Server),
    try
        Body(Base, Server)
    after
        exit(Server, kill),
        receive
            {'DOWN', Monitor, process, Server, _} -> ok
        end,
        flush_inputs()
    end.

flush_inputs() ->
    receive
        {input, _} -> flush_inputs()
    after 0 -> ok
    end.

%% The clock advances after the first pending response. No scheduler delay can
%% change which deadline start/2 accepted or force its fallback deadline.
deadline_boundary() ->
    with_server(<<"2026-01-01T00:00:01Z">>, [{200, <<"{\"status\":\"pending\"}">>}], <<>>, fun(
        Base, Server
    ) ->
        put(mistral_clock, [1767225600000, 1767225600000, 1767225602000]),
        Now = fun() ->
            [Time | Rest] = get(mistral_clock),
            put(mistral_clock, Rest),
            Time
        end,
        Native =
            {native, Base, <<Base/binary, "/api">>, <<"{}">>, fun(_, _) -> true end,
                fun(_) -> <<"{}">> end, fun(_) -> #{} end},
        try
            {ok, {_, _, Complete}} = albedo_mistral:start(Native, Now),
            queue_inputs(1),
            {error, <<"Mistral sign-in expired.">>} = Complete(fun(_) -> nil end),
            2 = length(requests(Server)),
            nil
        after
            erase(mistral_clock)
        end
    end).
