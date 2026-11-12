-module(albedo_provider).
%% Read saved provider credentials in file order.
-export([saved_values/2]).

%% The store's saved credentials, in file order.
saved_values(Home, Store) ->
    try albedo_credentials:accounts(albedo_credentials:creds_path(Home)) of
        {ok, Data} -> [Value || Value <- albedo_credentials:values(Data, Store), is_map(Value)];
        _ -> []
    catch
        _:_ -> []
    end.
