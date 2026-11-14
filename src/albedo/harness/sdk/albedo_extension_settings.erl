-module(albedo_extension_settings).
%% Forwarder for natives outside the SDK that still call the home lookup by
%% this name. albedo/harness/sdk/settings.gleam owns the behavior. Remove this
%% module once no Erlang caller names it.
-export([home/0]).

home() -> 'albedo@harness@sdk@settings':home().
