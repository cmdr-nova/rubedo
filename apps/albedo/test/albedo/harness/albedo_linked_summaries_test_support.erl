%% The processes `Pid` is linked to, for linked_summaries_test to find a
%% summary helper's guardian. Gleam has no binding for process_info/2.
-module(albedo_linked_summaries_test_support).
-export([links/1]).

links(Pid) ->
    {links, Links} = erlang:process_info(Pid, links),
    [Linked || Linked <- Links, is_pid(Linked)].
