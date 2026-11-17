%% A UI switch resolves a new upstream; this fixture exercises a retained one.
%% Only the HTTP boundary is fake. Resolution and streaming are production code.
-module(albedo_opencode_zen_test_support).
-export([reused_upstream_lanes/0]).

reused_upstream_lanes() ->
    {ok, _} = application:ensure_all_started(crypto),
    Home = filename:join(
        os:getenv("TMPDIR", "/tmp"),
        "zen-lanes-" ++ os:getpid() ++ "-" ++ integer_to_list(erlang:unique_integer([positive]))
    ),
    ok = file:make_dir(Home),
    {ok, Listen} = gen_tcp:listen(0, [
        binary,
        {active, false},
        {packet, http_bin},
        {ip, {127, 0, 0, 1}}
    ]),
    {ok, {_, Port}} = inet:sockname(Listen),
    URL = iolist_to_binary(io_lib:format("http://127.0.0.1:~B/v1", [Port])),
    {ok, Ledger} = 'albedo@harness@sdk@store':start(
        <<":memory:">>, <<>>, 'albedo@daemon@core_store':tables()
    ),
    Parent = self(),
    Server = spawn_link(fun() -> serve(Listen, Parent) end),
    try
        %% Whitespace is an explicitly credential-less profile, independent of
        %% any OPENCODE_* key in the test runner's environment.
        Profiles = maps:from_list([
            {Name, #{
                <<"extension">> => <<"opencode-zen">>,
                <<"baseUrl">> => URL,
                <<"apiKey">> => Key
            }}
         || {Name, Key} <-
                [{<<"keyed">>, <<"fixture-paid-key">>}, {<<"keyless">>, <<" ">>}]
        ]),
        ok = file:write_file(
            filename:join(Home, "config.json"),
            json:encode(#{<<"providers">> => Profiles})
        ),
        lists:foreach(
            fun({Profile, Resolved, Sends}) ->
                Context =
                    {model_context, unicode:characters_to_binary(Home), <<"zen-lanes-session">>,
                        Profile, <<"opencode-zen">>, Resolved, chat_completions, none, false, none,
                        'albedo@harness@sdk@key_environment':empty(),
                        'albedo@harness@sdk@extension':unscoped(Ledger)},
                {ok, Upstream} = 'albedo@harness@sdk@extension':upstream(
                    ['albedo@harness@extensions@opencode_zen@extension':extension()], Context
                ),
                Stream = element(4, Upstream),
                lists:foreach(
                    fun({Model, Key, Tools}) ->
                        Request = setelement(
                            6,
                            albedo_openai:request(
                                Model,
                                [{user, <<"hello">>}]
                            ),
                            {some, 1024}
                        ),
                        {ok, _} = Stream(Request, fun(_) -> continue end),
                        receive
                            {zen_request, Server, Headers, Body} ->
                                ExpectedAuth = <<"Bearer ", Key/binary>>,
                                ExpectedAuth = maps:get(<<"authorization">>, Headers),
                                Model = maps:get(<<"model">>, Body),
                                Names = [
                                    maps:get(<<"name">>, maps:get(<<"function">>, Tool))
                                 || Tool <- maps:get(<<"tools">>, Body, [])
                                ],
                                Tools = Names
                        after 5000 -> error(zen_request_not_received)
                        end
                    end,
                    Sends
                )
            end,
            [
                {<<"keyed">>, <<"fixture-free">>, [paid(), free()]},
                {<<"keyed">>, <<"paid-fixture">>, [free(), paid()]},
                {<<"keyless">>, <<"fixture-free">>, [keyless_paid(), free()]},
                {<<"keyless">>, <<"paid-fixture">>, [free(), keyless_paid()]}
            ]
        ),
        true
    after
        'albedo@harness@sdk@store':close(Ledger),
        unlink(Server),
        exit(Server, shutdown),
        gen_tcp:close(Listen),
        file:del_dir_r(Home)
    end.

paid() -> {<<"paid-fixture">>, <<"fixture-paid-key">>, []}.
free() -> {<<"fixture-free">>, <<"public">>, tools()}.
keyless_paid() -> {<<"paid-fixture">>, <<"public">>, tools()}.
tools() -> [<<"bash">>, <<"glob">>, <<"grep">>, <<"read">>].

serve(Listen, Parent) ->
    {ok, Socket} = gen_tcp:accept(Listen),
    try
        {ok, {http_request, 'POST', _, _}} = gen_tcp:recv(Socket, 0, 5000),
        Headers = headers(Socket, #{}),
        Length = binary_to_integer(maps:get(<<"content-length">>, Headers)),
        ok = inet:setopts(Socket, [{packet, raw}]),
        {ok, Body} = gen_tcp:recv(Socket, Length, 5000),
        Parent ! {zen_request, self(), Headers, json:decode(Body)},
        Response =
            <<"data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n">>,
        ok = gen_tcp:send(Socket, [
            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\nContent-Length: ",
            integer_to_list(byte_size(Response)),
            "\r\n\r\n",
            Response
        ])
    after
        gen_tcp:close(Socket)
    end,
    serve(Listen, Parent).

headers(Socket, Acc) ->
    case gen_tcp:recv(Socket, 0, 5000) of
        {ok, http_eoh} ->
            Acc;
        {ok, {http_header, _, Name, _, Value}} ->
            Key = string:lowercase(
                case Name of
                    Atom when is_atom(Atom) -> atom_to_binary(Atom);
                    Binary -> Binary
                end
            ),
            headers(Socket, Acc#{Key => Value})
    end.
