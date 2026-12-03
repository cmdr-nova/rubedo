-module(albedo_file_contained_ffi).
-export([read/1]).

%% OTP's file API cannot open relative to a directory descriptor. The helper
%% uses Python's Unix bindings and owns all descriptors until it exits.
read(Args) ->
    case {os:find_executable("python3"), code:priv_dir(albedo_file)} of
        {false, _} ->
            {error, enoexec};
        {_, {error, _}} ->
            {error, enoexec};
        {Python, Priv} ->
            Script = filename:join(Priv, "contained_read.py"),
            Port = open_port({spawn_executable, Python}, [
                binary, use_stdio, exit_status, {args, ["-I", Script | Args]}
            ]),
            collect(Port, [])
    end.

collect(Port, Chunks) ->
    receive
        {Port, {data, Chunk}} ->
            collect(Port, [Chunk | Chunks]);
        {Port, {exit_status, 0}} ->
            case iolist_to_binary(lists:reverse(Chunks)) of
                <<"B", Bytes/binary>> ->
                    {ok, Bytes};
                <<"Eoutside_root">> ->
                    {error, outside_root};
                <<"Enot_regular">> ->
                    {error, not_regular};
                <<"Etoo_large">> ->
                    {error, too_large};
                <<"E", Name/binary>> ->
                    try
                        {error, binary_to_existing_atom(Name, latin1)}
                    catch
                        error:badarg -> {error, eio}
                    end;
                _ ->
                    {error, eio}
            end;
        {Port, {exit_status, 142}} ->
            {error, etimedout};
        {Port, {exit_status, _}} ->
            {error, eio}
    end.
