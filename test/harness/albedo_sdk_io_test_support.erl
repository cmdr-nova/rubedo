-module(albedo_sdk_io_test_support).
-export([with_responses/3, with_endpoint/1, with_unreachable/1]).

listen() ->
    gen_tcp:listen(0, [binary, {active, false}, {packet, http_bin}, {ip, {127, 0, 0, 1}}]).

url(Listen) ->
    {ok, {_, Port}} = inet:sockname(Listen),
    iolist_to_binary(["http://127.0.0.1:", integer_to_list(Port), "/sdk"]).

with_unreachable(Run) ->
    {ok, Listen} = listen(),
    {Server, Monitor} = spawn_monitor(fun() -> reset_connections(Listen) end),
    try
        Run(url(Listen))
    after
        gen_tcp:close(Listen),
        exit(Server, kill),
        receive
            {'DOWN', Monitor, process, Server, _} -> ok
        end
    end.

reset_connections(Listen) ->
    case gen_tcp:accept(Listen) of
        {ok, Socket} ->
            _ = gen_tcp:recv(Socket, 0, 3000),
            inet:setopts(Socket, [{linger, {true, 0}}]),
            gen_tcp:close(Socket),
            reset_connections(Listen);
        {error, closed} ->
            ok
    end.

with_endpoint(Run) ->
    {ok, Listen} = listen(),
    Parent = self(),
    Ref = make_ref(),
    {Pid, Monitor} = spawn_monitor(fun() ->
        {ok, Socket} = gen_tcp:accept(Listen, 3000),
        try
            {ok, {http_request, Method, _, _}} = gen_tcp:recv(Socket, 0, 3000),
            Headers = headers(Socket, []),
            ok = inet:setopts(Socket, [{packet, raw}]),
            case Method of
                'GET' ->
                    false = lists:keymember('Content-Length', 1, Headers);
                'POST' ->
                    {'Content-Type', <<"application/octet-stream">>} = lists:keyfind(
                        'Content-Type', 1, Headers
                    ),
                    {ok, <<0, 255, 42>>} = gen_tcp:recv(Socket, 3, 3000)
            end,
            ok = gen_tcp:send(Socket, [
                "HTTP/1.1 418 Fixture\r\nX-Sdk-Fixture: present\r\n",
                "Content-Length: 3\r\nConnection: close\r\n\r\n",
                <<0, 255, 42>>
            ]),
            Parent ! {Ref, done}
        after
            gen_tcp:close(Socket)
        end
    end),
    try
        Result = Run(url(Listen)),
        receive
            {Ref, done} -> Result;
            {'DOWN', Monitor, process, Pid, Reason} -> error({fixture_failed, Reason})
        after 4000 -> error(fixture_timeout)
        end
    after
        gen_tcp:close(Listen),
        exit(Pid, kill),
        erlang:demonitor(Monitor, [flush])
    end.

headers(Socket, Acc) ->
    case gen_tcp:recv(Socket, 0, 3000) of
        {ok, http_eoh} -> Acc;
        {ok, {http_header, _, Name, _, Value}} -> headers(Socket, [{Name, Value} | Acc])
    end.

%% Provider byte-vector tests use the public device-flow credential callback.
%% Keep environment restoration and endpoint lifetime around every assertion.
with_responses(Environment, Responses, Body) ->
    {ok, Listen} = listen(),
    Url = url(Listen),
    Base = binary:part(Url, 0, byte_size(Url) - 4),
    Name = binary_to_list(Environment),
    Previous = os:getenv(Name),
    {Server, Monitor} = spawn_monitor(fun() -> respond(Listen, Responses) end),
    try
        os:putenv(Name, binary_to_list(Base)),
        Body(Base)
    after
        case Previous of
            false -> os:unsetenv(Name);
            _ -> os:putenv(Name, Previous)
        end,
        gen_tcp:close(Listen),
        exit(Server, kill),
        receive
            {'DOWN', Monitor, process, Server, _} -> ok
        end
    end.

respond(Listen, Responses) ->
    case gen_tcp:accept(Listen) of
        {ok, Socket} ->
            try
                {ok, {http_request, _, {abs_path, Path}, _}} = gen_tcp:recv(Socket, 0, 3000),
                _ = headers(Socket, []),
                {Path, Status, Body} = lists:keyfind(Path, 1, Responses),
                gen_tcp:send(Socket, [
                    "HTTP/1.1 ",
                    integer_to_binary(Status),
                    " Fixture\r\n",
                    "Content-Length: ",
                    integer_to_binary(byte_size(Body)),
                    "\r\nConnection: close\r\n\r\n",
                    Body
                ])
            after
                gen_tcp:close(Socket)
            end,
            respond(Listen, Responses);
        {error, closed} ->
            ok
    end.
