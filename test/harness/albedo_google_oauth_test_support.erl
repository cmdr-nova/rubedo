%% The Google account refresh and Colab account choice against a one-shot local token endpoint.
-module(albedo_google_oauth_test_support).
-export([refresh/2, signed_in/1]).

%% Refreshes the first account of AccountsJson against a server answering Status
%% and Body: {Result, creds.json after, the form the server received}.
refresh(AccountsJson, {Status, Body}) ->
    Home = home(AccountsJson),
    {Url, Await} = serve(Status, Body),
    Path = albedo_credentials:creds_path(Home),
    try
        Result = 'harness@google_oauth_test':refresh_saved(
            unicode:characters_to_binary(Home), unicode:characters_to_binary(Url)
        ),
        {Result, file_text(Path), Await()}
    after
        Await(),
        file:del_dir_r(Home)
    end.

signed_in(AccountsJson) ->
    Home = home(AccountsJson),
    try
        'albedo@harness@extensions@colab@accounts':signed_in(Home)
    after
        file:del_dir_r(Home)
    end.

home(AccountsJson) ->
    Home = filename:join(
        os:getenv("TMPDIR", "/tmp"),
        "albedo-google-" ++ integer_to_list(erlang:unique_integer([positive]))
    ),
    ok = filelib:ensure_path(Home),
    ok = file:write_file(
        filename:join(Home, "creds.json"),
        json:encode(#{<<"accounts">> => #{<<"google-colab">> => json:decode(AccountsJson)}})
    ),
    Home.

file_text(Path) ->
    {ok, Text} = file:read_file(Path),
    Text.

%% A one-shot token endpoint. The request reaches the parent before the
%% answer goes out, so by the time the client has its answer `Await` already
%% holds it; closing the listener ends a server nobody called.
serve(Status, Body) ->
    {ok, Listen} = gen_tcp:listen(0, [
        binary, {active, false}, {packet, http_bin}, {ip, {127, 0, 0, 1}}
    ]),
    {ok, {_, Port}} = inet:sockname(Listen),
    Parent = self(),
    Ref = make_ref(),
    spawn(fun() ->
        case gen_tcp:accept(Listen) of
            {ok, Socket} ->
                {ok, {http_request, _, _, _}} = gen_tcp:recv(Socket, 0, 30000),
                Length = headers(Socket, 0),
                ok = inet:setopts(Socket, [{packet, raw}]),
                {ok, Form} = gen_tcp:recv(Socket, Length, 30000),
                Parent ! {Ref, Form},
                ok = gen_tcp:send(Socket, [
                    "HTTP/1.1 ",
                    integer_to_list(Status),
                    " X\r\nContent-Type: application/json\r\n",
                    "Connection: close\r\nContent-Length: ",
                    integer_to_list(byte_size(Body)),
                    "\r\n\r\n",
                    Body
                ]),
                gen_tcp:close(Socket);
            {error, _} ->
                ok
        end
    end),
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ "/token",
    {Url, fun() ->
        _ = gen_tcp:close(Listen),
        receive
            {Ref, Form} -> Form
        after 0 -> <<"no request">>
        end
    end}.

headers(Socket, Length) ->
    case gen_tcp:recv(Socket, 0, 30000) of
        {ok, http_eoh} ->
            Length;
        {ok, {http_header, _, 'Content-Length', _, Value}} ->
            headers(Socket, binary_to_integer(Value));
        {ok, {http_header, _, _, _, _}} ->
            headers(Socket, Length)
    end.
