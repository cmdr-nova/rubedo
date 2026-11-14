-module(albedo_process).
%% Process helpers shared by the daemon, the harness, and the SDK.
-export([label/2, callback_name/1, collect_over/1]).

%% Names the calling process for observation, as {Kind, Id}.
label(Kind, Id) ->
    proc_lib:set_label({binary_to_atom(Kind), Id}),
    nil.

%% Function metadata only: never print a closure environment (it may hold secrets).
callback_name(Callback) ->
    {module, Module} = erlang:fun_info(Callback, module),
    {name, Name} = erlang:fun_info(Callback, name),
    <<(atom_to_binary(Module))/binary, ":", (atom_to_binary(Name))/binary>>.

%% Collects the calling process's garbage once its heap passes Words.
collect_over(Words) ->
    case erlang:process_info(self(), total_heap_size) of
        {total_heap_size, Size} when Size > Words ->
            erlang:garbage_collect(),
            nil;
        _ ->
            nil
    end.
