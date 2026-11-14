-module(albedo_claude_files).
%% Caller-local quarantine in the process dictionary, which no SDK helper
%% exposes. Upload, cache, rejection, and generation policy is Gleam.
-export([quarantined/2, quarantine/2]).

quarantined(Home, Account) -> get({?MODULE, Home, Account}) =:= true.

quarantine(Home, Account) ->
    put({?MODULE, Home, Account}, true),
    nil.
