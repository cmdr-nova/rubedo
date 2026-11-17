%% Process and port introspection for the MCP ownership tests. gleam_erlang
%% has no process_info or port monitor, so the tests find a process's stdio
%% port, the processes monitoring an owner, and confirm both ended here.
-module(albedo_mcp_ownership_test_support).
-export([
    monitored_by/1,
    has_port/1,
    port_clients/1,
    resources/1,
    assert_down/1,
    fake_server/0,
    control_dir/0,
    write_control/3,
    remove_control/1
]).

%% The processes monitoring `Pid`, without ports or resources.
monitored_by(Pid) ->
    case process_info(Pid, monitored_by) of
        {monitored_by, Monitoring} -> [P || P <- Monitoring, is_pid(P)];
        undefined -> []
    end.

has_port(Pid) ->
    case process_info(Pid, links) of
        {links, Links} -> lists:any(fun is_port/1, Links);
        undefined -> false
    end.

%% MCP stdio clients watching `Owner`: the monitoring processes that own a port.
port_clients(Owner) ->
    [Pid || Pid <- monitored_by(Owner), has_port(Pid)].

%% A monitor on each process and on every port it links, taken now.
resources(Pids) ->
    lists:append([
        begin
            Ports =
                case process_info(Pid, links) of
                    {links, Links} -> [Port || Port <- Links, is_port(Port)];
                    undefined -> []
                end,
            [
                {process, Pid, monitor(process, Pid)}
                | [{port, Port, monitor(port, Port)} || Port <- Ports]
            ]
        end
     || Pid <- Pids
    ]).

%% Every resource ends within five seconds, or this raises naming it.
assert_down(Resources) ->
    lists:foreach(
        fun({Kind, Resource, Monitor}) ->
            receive
                {'DOWN', Monitor, Kind, Resource, _} -> ok
            after 5000 -> error({resource_survived, Kind, Resource})
            end,
            case Kind of
                process -> false = is_process_alive(Resource);
                port -> undefined = erlang:port_info(Resource)
            end
        end,
        Resources
    ),
    nil.

%% The interpreter and script the fake stdio server runs as.
fake_server() ->
    {
        unicode:characters_to_binary(os:find_executable("python3")),
        filename:absname(<<"../../e2e/fake_mcp_server.py">>)
    }.

%% A fresh control directory for the fake server.
control_dir() ->
    Unique = integer_to_list(erlang:unique_integer([positive])),
    Dir = filename:join(os:getenv("TMPDIR", "/tmp"), "albedo-mcp-ownership-" ++ Unique),
    ok = file:make_dir(Dir),
    unicode:characters_to_binary(Dir).

write_control(Dir, Name, Contents) ->
    ok = file:write_file(filename:join(Dir, Name), Contents),
    nil.

remove_control(Dir) ->
    _ = file:del_dir_r(Dir),
    nil.
