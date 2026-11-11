-module(albedo_bedrock_profiles).
%% The foundation model each resolved application inference profile ARN
%% invokes, kept in $ALBEDO_HOME/bedrock-inference-profiles.json, and the
%% ARNs whose resolution failed lately, kept in memory.

-export([saved/2, save/3, recently_failed/1, failed/1]).

-define(STORE_FILE, "bedrock-inference-profiles.json").
-define(RETRY_MS, 600000).

saved(Home, Arn) ->
    case maps:get(Arn, read(Home), undefined) of
        Model when is_binary(Model), Model =/= <<>> -> {ok, Model};
        _ -> {error, nil}
    end.

save(Home, Arn, Model) ->
    Path = path(Home),
    Temp = Path ++ ".tmp",
    Body = json:encode((read(Home))#{Arn => Model}),
    case file:write_file(Temp, Body) of
        ok ->
            _ = file:rename(Temp, Path),
            nil;
        _ ->
            nil
    end.

recently_failed(Arn) ->
    case persistent_term:get({?MODULE, failed, Arn}, undefined) of
        At when is_integer(At) -> erlang:monotonic_time(millisecond) - At < ?RETRY_MS;
        _ -> false
    end.

failed(Arn) ->
    persistent_term:put({?MODULE, failed, Arn}, erlang:monotonic_time(millisecond)),
    nil.

read(Home) ->
    case file:read_file(path(Home)) of
        {ok, Body} ->
            try json:decode(Body) of
                Map when is_map(Map) -> Map;
                _ -> #{}
            catch
                _:_ -> #{}
            end;
        _ ->
            #{}
    end.

path(Home) -> filename:join(unicode:characters_to_list(Home), ?STORE_FILE).
