%% Routes SIGTERM through the registry's ordinary shutdown drain.
-module(albedo_sigterm).
-behaviour(gen_event).
-export([install/2]).
-export([
    init/1,
    handle_event/2,
    handle_call/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).

-define(BACKSTOP_MARGIN_MS, 5000).

%% A failed swap removes OTP's handler, so add ours before deleting it.
install(Request, DrainMs) when is_function(Request, 0), is_integer(DrainMs), DrainMs > 0 ->
    try gen_event:add_handler(erl_signal_server, ?MODULE, {Request, DrainMs}) of
        ok ->
            remove(erl_signal_handler),
            settle();
        Refused ->
            {error, describe("could not add the SIGTERM handler: ", Refused)}
    catch
        Class:Reason ->
            {error, describe("could not add the SIGTERM handler: ", {Class, Reason})}
    end.

%% Verify the installed state even if terminate/2 failed during deletion.
settle() ->
    case installed() of
        {true, false} ->
            {ok, nil};
        {true, true} ->
            remove(?MODULE),
            case installed() of
                {false, true} ->
                    {error,
                        <<"could not remove OTP's default SIGTERM handler; it stays in place">>};
                Handlers ->
                    {error,
                        describe(
                            "could not remove OTP's default SIGTERM handler or this one; installed: ",
                            Handlers
                        )}
            end;
        Handlers ->
            {error,
                describe("the SIGTERM handlers changed while installing; installed: ", Handlers)}
    end.

%% Returns {AlbedoHandlerPresent, OtpHandlerPresent}, or an unknown state.
installed() ->
    try gen_event:which_handlers(erl_signal_server) of
        Handlers -> {lists:member(?MODULE, Handlers), lists:member(erl_signal_handler, Handlers)}
    catch
        Class:Reason -> {unknown, {Class, Reason}}
    end.

remove(Handler) ->
    try gen_event:delete_handler(erl_signal_server, Handler, []) of
        _ -> ok
    catch
        _:_ -> ok
    end.

init({Request, DrainMs}) -> {ok, {waiting, Request, DrainMs}}.

%% gen_event removes handlers that raise, so drain failures must be caught.
handle_event(sigterm, {waiting, Request, DrainMs}) ->
    try
        arm_backstop(DrainMs + ?BACKSTOP_MARGIN_MS),
        log("stopping: received SIGTERM~n", []),
        Request()
    catch
        Class:Reason -> stop("could not request the drain (~p: ~0p)", [Class, Reason])
    end,
    {ok, signalled};
handle_event(sigterm, signalled) ->
    {ok, signalled};
%% Preserve the other clauses from OTP 29's erl_signal_handler.
handle_event(sigusr1, State) ->
    erlang:halt("Received SIGUSR1"),
    {ok, State};
handle_event(sigquit, State) ->
    erlang:halt(),
    {ok, State};
handle_event(_Signal, State) ->
    {ok, State}.

handle_call(_Request, State) -> {ok, ok, State}.

handle_info(_Message, State) -> {ok, State}.

terminate(_Reason, _State) -> ok.

code_change(_OldVsn, State, _Extra) -> {ok, State}.

%% Event-manager timers reach every handler, including ones without handle_info.
arm_backstop(AfterMs) ->
    try
        spawn(fun() ->
            receive
            after AfterMs -> ok
            end,
            %% Keep the final halt independent of blocked logging, cleanup or init:stop.
            try
                spawn(fun() ->
                    stop("the drain did not end the daemon within ~b ms", [AfterMs])
                end)
            catch
                error:system_limit -> ok
            end,
            receive
            after ?BACKSTOP_MARGIN_MS -> ok
            end,
            erlang:halt(0)
        end)
    of
        _ -> ok
    catch
        error:system_limit -> erlang:halt(0)
    end.

stop(Format, Arguments) ->
    log("stopping: " ++ Format ++ "; stopping the VM without the drain~n", Arguments),
    try
        albedo_code:cleanup()
    catch
        _:_ -> ok
    end,
    try
        init:stop()
    catch
        _:_ -> ok
    end.

log(Format, Arguments) ->
    try
        io:format(standard_error, Format, Arguments)
    catch
        _:_ -> ok
    end.

describe(Prefix, Reason) ->
    unicode:characters_to_binary([Prefix, io_lib:format("~0p", [Reason])]).
