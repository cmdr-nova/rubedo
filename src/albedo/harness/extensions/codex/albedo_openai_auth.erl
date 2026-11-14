-module(albedo_openai_auth).
%% The credential-store primitives Codex's revoked-account pruning needs: the
%% settings lock, raw creds.json sections, and the journaled settings commit.
%% No SDK helper exposes them. The pruning policy is Gleam (codex/accounts).
-export([
    with_credentials_lock/2,
    stored_accounts/1,
    oauth_values/2,
    read_settings/2,
    commit_settings/2
]).

with_credentials_lock(Home, Run) ->
    case
        albedo_settings_lock:with_lock(
            directory(Home),
            Run,
            fun() -> {error, <<"credential store is busy">>} end
        )
    of
        {ok, Email} when is_binary(Email) -> {ok, Email};
        {error, Reason} when is_binary(Reason) -> {error, Reason};
        _ -> {error, <<"could not remove revoked Codex credential">>}
    end.

%% {ok, Accounts}, {error, true} when creds.json is missing, or {error, false}.
stored_accounts(Home) ->
    case albedo_credentials:accounts(albedo_credentials:creds_path(Home)) of
        {ok, Data} -> {ok, Data};
        {error, enoent} -> {error, true};
        {error, _} -> {error, false}
    end.

oauth_values(Data, Key) -> albedo_credentials:oauth(Data, Key).

read_settings(Home, Name) ->
    try
        {ok, albedo_settings_store:read(settings_home(Home), Name)}
    catch
        _:_ -> {error, nil}
    end.

commit_settings(Home, Documents) ->
    try albedo_settings_store:commit_group(settings_home(Home), Documents) of
        ok -> {ok, nil};
        _ -> {error, nil}
    catch
        _:_ -> {error, nil}
    end.

directory(Home) -> filename:dirname(albedo_credentials:creds_path(Home)).

settings_home(Home) -> unicode:characters_to_binary(directory(Home)).
