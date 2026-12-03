-module(albedo_model_stream_test_ffi).
-export([stalled_endpoint/0]).

stalled_endpoint() ->
    {ok, Listener} = gen_tcp:listen(0, [binary, {ip, {127, 0, 0, 1}}, {active, false}]),
    {ok, Port} = inet:port(Listener),
    spawn(fun() ->
        try
            {ok, Socket} = gen_tcp:accept(Listener, 10000),
            try
                {ok, _} = gen_tcp:recv(Socket, 0, 10000),
                ok = gen_tcp:send(
                    Socket, <<"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1\r\na\r\n">>
                ),
                gen_tcp:recv(Socket, 0, 10000)
            after
                gen_tcp:close(Socket)
            end
        after
            gen_tcp:close(Listener)
        end
    end),
    Port.
