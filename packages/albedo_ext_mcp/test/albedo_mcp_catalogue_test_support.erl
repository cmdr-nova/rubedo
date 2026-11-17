-module(albedo_mcp_catalogue_test_support).
-export([legacy_v2_cache/0, fresh_node_reads_v2_cache/0]).
-define(CATALOGUE, 'albedo@harness@extensions@mcp@catalogue').

%% A pre-migration cache, including header paths and every summary kind. This
%% guards upgrades and rollback, which live discovery scenarios cannot cover.
legacy_v2_cache() ->
    Operation = #{
        advertised => <<"mcp_legacy_echo_1234567890">>,
        server => <<"legacy">>,
        kind => tool,
        raw => <<"echo">>,
        timeout => 60000,
        description => <<"Untrusted legacy description">>,
        schema => #{<<"type">> => <<"object">>},
        headers => [{[<<"nested">>, <<"count">>], <<"Count">>}]
    },
    Summary = #{
        description => <<"Server instructions">>,
        resources => [#{<<"uri">> => <<"file:///old">>, <<"description">> => <<"old resource">>}],
        resource_templates => [
            #{<<"uriTemplate">> => <<"file:///{id}">>, <<"description">> => <<>>}
        ],
        prompts => [#{<<"name">> => <<"review">>, <<"description">> => <<"Review code">>}]
    },
    Legacy = {2, [Operation], Summary},
    {some, Catalogue = {Operations, _}} = ?CATALOGUE:saved({some, term_to_binary(Legacy)}),
    Legacy = binary_to_term(?CATALOGUE:encode(Catalogue), [safe]),
    [#{<<"name">> := <<"mcp_legacy_echo_1234567890">>, <<"parameters">> := Schema}] =
        json:decode(?CATALOGUE:definitions(Operations)),
    Schema = maps:get(schema, Operation),
    [{operation, _, _, _, _, _, _, _, Headers}] = Operations,
    [{<<"Mcp-Param-Count">>, <<"7">>}] = 'albedo@harness@extensions@mcp@param_headers':values(
        Headers, #{<<"nested">> => #{<<"count">> => 7}}
    ),
    none = ?CATALOGUE:saved({some, <<"not an external term">>}),
    none = ?CATALOGUE:saved({some, term_to_binary({1, [], <<>>})}),
    none = ?CATALOGUE:saved({some, term_to_binary({2, [Operation], Summary, extra})}),
    none = ?CATALOGUE:saved({some, term_to_binary([2, [Operation], Summary])}),
    none = ?CATALOGUE:saved({some, term_to_binary({2, [Operation#{kind => other}], Summary})}),
    none = ?CATALOGUE:saved(none),
    true.

%% A new daemon reads its cache before anything creates the cache's atoms, and
%% safe decoding refuses atoms the node does not know. Decode in a fresh node
%% that shares only the code path, so atoms this node made cannot hide a
%% missing key. The catalogue uses every key and kind the encoder writes.
fresh_node_reads_v2_cache() ->
    Operation = fun(Kind, Headers) ->
        {operation, <<"mcp_fresh_", (atom_to_binary(Kind))/binary>>, <<"fresh">>, Kind,
            atom_to_binary(Kind), 60000, <<"Fresh">>, #{<<"type">> => <<"object">>}, Headers}
    end,
    Item = fun(Name) -> [{summary_item, Name, <<"About ", Name/binary>>}] end,
    Catalogue = {
        [
            Operation(tool, [{[<<"nested">>, <<"count">>], <<"Count">>}]),
            Operation(resource, []),
            Operation(prompt, [])
        ],
        {summary, <<"Server instructions">>, Item(<<"file:///a">>), Item(<<"file:///{id}">>),
            Item(<<"review">>)}
    },
    Encoded = ?CATALOGUE:encode(Catalogue),
    Root = code:root_dir(),
    Paths = [Dir || Dir <- code:get_path(), not lists:prefix(Root, Dir)],
    {ok, Peer, _} = peer:start_link(#{
        connection => standard_io,
        args => lists:append([["-pa", Dir] || Dir <- Paths])
    }),
    try
        {some, Catalogue} = peer:call(Peer, ?CATALOGUE, saved, [{some, Encoded}])
    after
        peer:stop(Peer)
    end,
    true.
