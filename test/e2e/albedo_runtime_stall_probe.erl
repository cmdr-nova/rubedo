%% Hold the real runtime actor still, as a kernel stop it runs inline would.
-module(albedo_runtime_stall_probe).
-export([suspend_json/0, resume_json/0]).

runtime() ->
    [Runtime] = [Pid || Pid <- erlang:processes(),
        case proc_lib:get_label(Pid) of {albedo_runtime, _} -> true; _ -> false end],
    Runtime.

%% sys calls acknowledge suspension/resumption of the real runtime owner.
suspend_json() ->
    ok = sys:suspend(runtime()),
    json:encode(#{suspended => true}).

resume_json() ->
    ok = sys:resume(runtime()),
    json:encode(#{resumed => true}).
