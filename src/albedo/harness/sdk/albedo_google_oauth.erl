-module(albedo_google_oauth).
%% Google browser sign-in exchange and public account identity. Stored-account
%% renewal is exclusively google_oauth.gleam through the credentials SDK.

-export([exchange/4, email/2]).

%% Legacy browser callback adapters. Token interpretation and HTTP are typed.
exchange(#{name := Name, client_id := Id, client_secret := Secret}, TokenUrl, Code, Redirect) ->
    App = {app, Name, Id, Secret, unicode:characters_to_binary(TokenUrl)},
    case 'albedo@harness@sdk@google_oauth':exchange(App, Code, Redirect) of
        {ok, {tokens, Access, Refresh, {some, Expires}}} ->
            {ok, #{<<"access">> => Access, <<"refresh">> => Refresh, <<"expires">> => Expires}};
        Error ->
            Error
    end.

email(Url, Access) ->
    case 'albedo@harness@sdk@google_oauth':email(unicode:characters_to_binary(Url), Access) of
        <<>> -> #{};
        Email -> #{<<"email">> => Email}
    end.
