-module(albedo_mcp_catalogue_test_support).
-export([legacy_v2_cache/0]).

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
    {ok, Catalogue = {Operations, _}} = albedo_mcp_catalogue:saved({some, term_to_binary(Legacy)}),
    Legacy = binary_to_term(albedo_mcp_catalogue:encode_catalogue(Catalogue), [safe]),
    [#{<<"name">> := <<"mcp_legacy_echo_1234567890">>, <<"parameters">> := Schema}] =
        json:decode('albedo@harness@extensions@mcp@catalogue':definitions(Operations)),
    Schema = maps:get(schema, Operation),
    [{operation, _, _, _, _, _, _, _, Headers}] = Operations,
    [{<<"Mcp-Param-Count">>, <<"7">>}] = 'albedo@harness@extensions@mcp@param_headers':values(
        Headers, #{<<"nested">> => #{<<"count">> => 7}}
    ),
    none = albedo_mcp_catalogue:saved({some, <<"not an external term">>}),
    none = albedo_mcp_catalogue:saved({some, term_to_binary({1, [], <<>>})}),
    true.
