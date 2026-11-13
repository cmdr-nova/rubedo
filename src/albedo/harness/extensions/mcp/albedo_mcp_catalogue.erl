-module(albedo_mcp_catalogue).
%% External-term v2 compatibility and native binary/JSON boundaries only.
-export([
    discover/1,
    encode_catalogue/1,
    saved/1,
    bounded/2,
    encoded_size/1,
    encode_json/1,
    flatten_whitespace/1,
    invalid_annotation/2
]).

-define(CATALOGUE, 'albedo@harness@extensions@mcp@catalogue').

%% Keep the native discovery entrypoint for lifecycle instrumentation. The
%% caller's existing catch boundary also handles malformed foreign values.
discover(#{name := Name, client := Client, call_timeout := Timeout, config := Config}) ->
    try ?CATALOGUE:discover(Name, Client, Timeout, Config) of
        {ok, {Operations, Summary}} -> {ok, Operations, Summary};
        {error, nil} -> {error, discovery_failed}
    catch
        _:_ -> {error, discovery_failed}
    end.

%% Existing saved catalogues use atom-keyed maps, not Gleam records. Keep the
%% exact v2 shape so both old and new daemons can read the same cache.
encode_catalogue({Operations, Summary}) ->
    term_to_binary(
        {2, [saved_operation(Operation) || Operation <- Operations], saved_summary(Summary)}
    ).

saved({some, Encoded}) when is_binary(Encoded) ->
    try binary_to_term(Encoded, [safe]) of
        {2, Operations, Summary} when is_list(Operations), is_map(Summary) ->
            {ok, {[operation(Operation) || Operation <- Operations], summary(Summary)}};
        _ ->
            none
    catch
        _:_ -> none
    end;
saved(_) ->
    none.

saved_operation({operation, Advertised, Server, Kind, Raw, Timeout, Description, Schema, Headers}) ->
    Operation = #{
        advertised => Advertised,
        server => Server,
        kind => Kind,
        raw => Raw,
        timeout => Timeout,
        description => Description,
        schema => Schema
    },
    case Headers of
        [] -> Operation;
        _ -> Operation#{headers => Headers}
    end.

operation(
    #{
        advertised := Advertised,
        server := Server,
        kind := Kind,
        raw := Raw,
        timeout := Timeout,
        description := Description,
        schema := Schema
    } = Operation
) when
    is_binary(Advertised),
    is_binary(Server),
    is_binary(Raw),
    is_integer(Timeout),
    is_binary(Description),
    is_map(Schema),
    (Kind =:= tool orelse Kind =:= resource orelse Kind =:= prompt)
->
    Headers = maps:get(headers, Operation, []),
    true = is_list(Headers),
    true = lists:all(
        fun
            ({Path, Name}) ->
                is_list(Path) andalso lists:all(fun is_binary/1, Path) andalso is_binary(Name);
            (_) ->
                false
        end,
        Headers
    ),
    {operation, Advertised, Server, Kind, Raw, Timeout, Description, Schema, Headers}.

saved_summary({summary, Description, Resources, Templates, Prompts}) ->
    #{
        description => Description,
        resources => saved_items(Resources, <<"uri">>),
        resource_templates => saved_items(Templates, <<"uriTemplate">>),
        prompts => saved_items(Prompts, <<"name">>)
    }.

saved_items(Items, Key) ->
    [
        #{Key => Identifier, <<"description">> => Description}
     || {summary_item, Identifier, Description} <- Items
    ].

summary(Summary) ->
    Description = maps:get(description, Summary, <<>>),
    true = is_binary(Description),
    {summary, Description, items(maps:get(resources, Summary, []), <<"uri">>),
        items(maps:get(resource_templates, Summary, []), <<"uriTemplate">>),
        items(maps:get(prompts, Summary, []), <<"name">>)}.

items(Items, Key) ->
    lists:map(
        fun(Item) ->
            Identifier = maps:get(Key, Item, <<>>),
            Description = maps:get(<<"description">>, Item, <<>>),
            true = is_binary(Identifier) andalso is_binary(Description),
            {summary_item, Identifier, Description}
        end,
        Items
    ).

bounded(Value, Limit) -> binary:part(Value, 0, min(byte_size(Value), Limit)).
encoded_size(Value) -> iolist_size(json:encode(Value)).
encode_json(Value) -> iolist_to_binary(json:encode(Value)).
flatten_whitespace(Value) ->
    try
        re:replace(Value, <<"\\s+">>, <<" ">>, [global, unicode, {return, binary}])
    catch
        _:_ -> <<>>
    end.
invalid_annotation(Server, Tool) ->
    logger:warning(
        "MCP server ~ts: tool ~ts has an invalid x-mcp-header and is left out",
        [Server, Tool]
    ),
    nil.
