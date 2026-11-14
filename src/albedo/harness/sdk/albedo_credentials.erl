-module(albedo_credentials).
%% Forwarder for Erlang natives that still call the creds.json helpers by this
%% name. albedo/harness/sdk/credential_store.gleam owns the behavior. This
%% module only restores the native return shapes those callers match: `ok`
%% for a write and a character-list creds_path. Remove it once no Erlang
%% caller names it.

-export([
    creds_path/1,
    read/1,
    read_json/1,
    read_json/2,
    write/2,
    write/3,
    stale/2,
    accounts/1,
    put_accounts/2,
    mcp/1,
    values/2,
    oauth/2,
    put_values/3
]).

-define(STORE, 'albedo@harness@sdk@credential_store').

creds_path(Home) -> filename:join(unicode:characters_to_list(Home), "creds.json").

read(Path) -> ?STORE:read(Path).

read_json(Path) -> ?STORE:read_json(Path).

read_json(Path, Default) -> ?STORE:read_json_or(Path, Default).

write(Path, Data) -> written(?STORE:write(Path, Data)).

write(Path, Data, Options) ->
    Mode =
        case proplists:get_value(mode, Options) of
            undefined -> none;
            Value -> {some, Value}
        end,
    written(?STORE:write_with(Path, Data, lists:member(sync, Options), Mode)).

written({ok, nil}) -> ok;
written(Error) -> Error.

stale(Path, MaxAgeMs) -> ?STORE:stale(Path, MaxAgeMs).

accounts(Path) -> ?STORE:accounts(Path).

put_accounts(Path, Accounts) -> written(?STORE:put_accounts(Path, Accounts)).

mcp(Home) -> ?STORE:mcp(Home).

values(Data, Key) -> ?STORE:values(Data, Key).

oauth(Data, Key) -> ?STORE:oauth(Data, Key).

put_values(Data, Key, Values) -> ?STORE:put_values(Data, Key, Values).
