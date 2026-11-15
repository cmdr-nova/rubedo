%% Forwarder for the Erlang natives that name Python children by this module:
%% the kernel launchers, terminals, ssh, the SDK helper and discord. They pass
%% character lists, so this converts them. process_name.gleam owns the
%% behavior. Remove this once no caller names it.
-module(albedo_process_name).
-export([python/2]).

python(Python, Role) ->
    'albedo@harness@process_name':python(
        unicode:characters_to_binary(Python), unicode:characters_to_binary(Role)
    ).
