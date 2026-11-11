-module(albedo_bedrock_converse_http_fixture).
-export([
    start/3,
    url/1,
    stop/1,
    await_closed/1,
    frame/2,
    record/1,
    events/0,
    clear_events/0,
    hex_size/1,
    string_size/1,
    raise_callback/0,
    caught_callback/1
]).

%% A random-port, loopback-only disposable HTTP peer. All delays run in the
%% peer, not the test caller. No credential, endpoint, or live state involved.
start(Status, ContentType, Actions) ->
    {ok, Listen} = gen_tcp:listen(0, [
        binary,
        {ip, {127, 0, 0, 1}},
        {active, false},
        {reuseaddr, true},
        {packet, raw}
    ]),
    {ok, {{127, 0, 0, 1}, Port}} = inet:sockname(Listen),
    Owner = self(),
    Pid = spawn(fun() ->
        case gen_tcp:accept(Listen, 10000) of
            {ok, Socket} ->
                gen_tcp:close(Listen),
                ok = inet:setopts(Socket, [{nodelay, true}]),
                case request(Socket, <<>>) of
                    ok -> actions(Socket, Status, ContentType, Actions, Owner);
                    _ -> gen_tcp:close(Socket)
                end;
            _ ->
                gen_tcp:close(Listen)
        end
    end),
    URL = iolist_to_binary(io_lib:format("http://127.0.0.1:~B/converse-stream", [Port])),
    {fixture, Pid, Listen, URL}.

url({fixture, _, _, URL}) -> URL.
stop({fixture, Pid, Listen, _}) ->
    exit(Pid, shutdown),
    gen_tcp:close(Listen),
    nil.
await_closed({fixture, Pid, _, _}) ->
    receive
        {converse_fixture_closed, Pid} -> true
    after 5000 -> false
    end.

request(Socket, Buffer) ->
    case binary:match(Buffer, <<"\r\n\r\n">>) of
        {End, 4} ->
            <<Head:End/binary, _:4/binary, Body/binary>> = Buffer,
            Lines = binary:split(Head, <<"\r\n">>, [global]),
            [Length] = [
                binary_to_integer(string:trim(Value))
             || Line <- Lines,
                [Name, Value] <- [binary:split(Line, <<":">>)],
                string:lowercase(Name) =:= <<"content-length">>
            ],
            request_body(Socket, Body, Length);
        nomatch ->
            case gen_tcp:recv(Socket, 0, 10000) of
                {ok, Bytes} -> request(Socket, <<Buffer/binary, Bytes/binary>>);
                Error -> Error
            end
    end.
request_body(_, Body, Length) when byte_size(Body) >= Length -> ok;
request_body(Socket, Body, Length) ->
    case gen_tcp:recv(Socket, Length - byte_size(Body), 10000) of
        {ok, Bytes} -> request_body(Socket, <<Body/binary, Bytes/binary>>, Length);
        Error -> Error
    end.

actions(Socket, Status, ContentType, [headers | Rest], Owner) ->
    Head = [
        <<"HTTP/1.1 ">>,
        integer_to_binary(Status),
        <<" fixture\r\ncontent-type: ">>,
        ContentType,
        <<"\r\ntransfer-encoding: chunked\r\n\r\n">>
    ],
    next(Socket, gen_tcp:send(Socket, Head), Status, ContentType, Rest, Owner);
actions(Socket, Status, ContentType, [{send, Bytes} | Rest], Owner) ->
    Chunk = [integer_to_binary(byte_size(Bytes), 16), <<"\r\n">>, Bytes, <<"\r\n">>],
    next(Socket, gen_tcp:send(Socket, Chunk), Status, ContentType, Rest, Owner);
actions(Socket, Status, ContentType, [{raw, Bytes} | Rest], Owner) ->
    next(Socket, gen_tcp:send(Socket, Bytes), Status, ContentType, Rest, Owner);
actions(Socket, Status, ContentType, [{delay, Ms} | Rest], Owner) ->
    receive
    after Ms -> actions(Socket, Status, ContentType, Rest, Owner)
    end;
actions(Socket, Status, ContentType, [finish | Rest], Owner) ->
    next(Socket, gen_tcp:send(Socket, <<"0\r\n\r\n">>), Status, ContentType, Rest, Owner);
actions(Socket, Status, ContentType, [receive_request | Rest], Owner) ->
    next(Socket, request(Socket, <<>>), Status, ContentType, Rest, Owner);
actions(Socket, _, _, [disconnect | _], Owner) ->
    gen_tcp:close(Socket),
    Owner ! {converse_fixture_closed, self()};
actions(Socket, _, _, [], Owner) ->
    closed(Socket, Owner).

next(Socket, ok, Status, ContentType, Rest, Owner) ->
    actions(Socket, Status, ContentType, Rest, Owner);
next(Socket, {error, _}, _, _, _, Owner) ->
    gen_tcp:close(Socket),
    Owner ! {converse_fixture_closed, self()}.
closed(Socket, Owner) ->
    case gen_tcp:recv(Socket, 0, 5000) of
        {error, closed} -> Owner ! {converse_fixture_closed, self()};
        {error, timeout} -> closed(Socket, Owner);
        {error, _} -> Owner ! {converse_fixture_closed, self()};
        {ok, _} -> closed(Socket, Owner)
    end,
    gen_tcp:close(Socket).

hex_size(Bytes) -> integer_to_binary(byte_size(Bytes), 16).
string_size(Text) -> integer_to_binary(byte_size(Text)).
raise_callback() -> erlang:error(converse_fixture_callback).
caught_callback(Run) ->
    try
        Run(),
        false
    catch
        error:converse_fixture_callback -> true
    end.

frame(Headers, Payload) ->
    H = iolist_to_binary([
        <<(byte_size(Name)):8, Name/binary, 7:8, (byte_size(Value)):16, Value/binary>>
     || {Name, Value} <- Headers
    ]),
    Prelude = <<(16 + byte_size(H) + byte_size(Payload)):32, (byte_size(H)):32>>,
    Message = <<Prelude/binary, (erlang:crc32(Prelude)):32, H/binary, Payload/binary>>,
    <<Message/binary, (erlang:crc32(Message)):32>>.

record(Event) ->
    put(converse_http_test_events, [
        Event
        | case get(converse_http_test_events) of
            undefined -> [];
            Events -> Events
        end
    ]),
    nil.
events() ->
    case erase(converse_http_test_events) of
        undefined -> [];
        Events -> lists:reverse(Events)
    end.
clear_events() ->
    erase(converse_http_test_events),
    nil.
