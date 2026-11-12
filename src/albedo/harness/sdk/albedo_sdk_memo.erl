%% One owner serializes cache mutation, capacity eviction, and expiry sweeping.
-module(albedo_sdk_memo).
-behaviour(gen_server).
-export([put/3, get/2, remove/2, init/1, handle_call/3, handle_cast/2, handle_info/2]).
-define(CAPACITY, 1024).
-define(SWEEP_MS, 1000).

put(Namespace, Key, Entry) -> call({put, Namespace, Key, Entry}).
get(Namespace, Key) -> call({get, Namespace, Key}).
remove(Namespace, Key) -> call({remove, Namespace, Key}).

call(Message) ->
    case gen_server:start({local, ?MODULE}, ?MODULE, [], []) of
        {ok, Owner} -> gen_server:call(Owner, Message);
        {error, {already_started, Owner}} -> gen_server:call(Owner, Message)
    end.

init([]) ->
    erlang:send_after(?SWEEP_MS, self(), sweep),
    {ok, #{}}.

handle_call({put, Namespace, Key, Entry}, _, Namespaces) ->
    Entries = sweep(maps:get(Namespace, Namespaces, #{})),
    Replaced = maps:remove(Key, Entries),
    Bounded =
        case map_size(Replaced) >= ?CAPACITY of
            true ->
                {_, Oldest} = lists:min([
                    {Order, Name}
                 || {Name, {Order, _}} <- maps:to_list(Replaced)
                ]),
                maps:remove(Oldest, Replaced);
            false ->
                Replaced
        end,
    Updated = Bounded#{Key => {erlang:unique_integer([monotonic]), Entry}},
    {reply, nil, Namespaces#{Namespace => Updated}};
handle_call({get, Namespace, Key}, _, Namespaces) ->
    Entries = maps:get(Namespace, Namespaces, #{}),
    Reply =
        case maps:find(Key, Entries) of
            {ok, {_, Entry}} ->
                case live(Entry) of
                    true -> {ok, Entry};
                    false -> {error, nil}
                end;
            error ->
                {error, nil}
        end,
    {reply, Reply, Namespaces};
handle_call({remove, Namespace, Key}, _, Namespaces) ->
    Entries = maps:remove(Key, maps:get(Namespace, Namespaces, #{})),
    {reply, nil, Namespaces#{Namespace => Entries}}.

handle_cast(_, State) -> {noreply, State}.
handle_info(sweep, Namespaces) ->
    Updated = maps:filtermap(
        fun(_, Entries) ->
            case sweep(Entries) of
                Empty when map_size(Empty) =:= 0 -> false;
                Kept -> {true, Kept}
            end
        end,
        Namespaces
    ),
    erlang:send_after(?SWEEP_MS, self(), sweep),
    {noreply, Updated}.

sweep(Entries) -> maps:filter(fun(_, {_, Entry}) -> live(Entry) end, Entries).
live({_, {system_before, Until}}) -> erlang:system_time(millisecond) < Until;
live({_, {monotonic_before, Until}}) -> erlang:monotonic_time(millisecond) < Until.
