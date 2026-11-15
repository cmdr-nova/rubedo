%% The port that runs the albedo-render binary (native/render). This stays
%% Erlang because Gleam has no port library. sdk/renderer.gleam owns finding
%% the binary, scratch directories, parsing its report and fitting images.
-module(albedo_render).
-export([run/3]).

%% The binary's stdout, stderr merged in so failures explain themselves.
run(Bin, Args, TimeoutMs) ->
    Port = open_port(
        {spawn_executable, Bin},
        [{args, Args}, exit_status, binary, hide, stderr_to_stdout]
    ),
    drain(Port, [], TimeoutMs).

drain(Port, Acc, TimeoutMs) ->
    receive
        {Port, {data, Data}} ->
            drain(Port, [Data | Acc], TimeoutMs);
        {Port, {exit_status, 0}} ->
            {ok, iolist_to_binary(lists:reverse(Acc))};
        {Port, {exit_status, _}} ->
            {error, iolist_to_binary(["renderer failed: " | lists:reverse(Acc)])};
        {Port, eof} ->
            drain(Port, Acc, TimeoutMs)
    after TimeoutMs ->
        _ =
            try
                port_close(Port)
            catch
                _:_ -> ok
            end,
        {error, <<"the renderer timed out">>}
    end.
