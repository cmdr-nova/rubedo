-module(albedo_claude_files).
%% Only caller-local quarantine state. Upload, cache, and rejection policy is Gleam.
-export([quarantined/2, quarantine/2]).

quarantined(Home, Account) -> get({?MODULE, Home, Account}) =:= true.

quarantine(Home, Account) ->
    put({?MODULE, Home, Account}, true),
    nil.
