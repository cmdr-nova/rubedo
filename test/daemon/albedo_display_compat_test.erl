%% Queued submissions and committed displays are stored as Erlang terms. A
%% daemon restarted onto a newer record shape must still read every saved
%% generation, or a restart loses queued input and user history.
-module(albedo_display_compat_test).
-include_lib("eunit/include/eunit.hrl").

image() -> {image_metadata, <<"image/png">>, 2, 3, 70}.

displays_saved_before_file_metadata_read_without_files_test() ->
    WithoutTitle = {display, <<"hi">>, <<"chat">>, <<"c">>, none, {some, image()}},
    WithoutFiles = {display, <<"hi">>, <<"chat">>, <<"c">>, none, [image()], {some, <<"hi">>}},
    ?assertEqual(
        {display, <<"hi">>, <<"chat">>, <<"c">>, none, [image()], none, []},
        'albedo@daemon@operations':decode_display(term_to_binary(WithoutTitle))
    ),
    ?assertEqual(
        {display, <<"hi">>, <<"chat">>, <<"c">>, none, [image()], {some, <<"hi">>}, []},
        'albedo@daemon@operations':decode_display(term_to_binary(WithoutFiles))
    ).

submissions_saved_before_file_metadata_read_without_files_test() ->
    Fields = [<<"shown">>, <<"sent">>, <<"c">>, chat, [], none, none],
    WithoutTitle = list_to_tuple([submission | Fields]),
    WithoutFiles = list_to_tuple([submission | Fields ++ [{some, <<"shown">>}]]),
    ?assertEqual(
        list_to_tuple([submission | Fields ++ [none, []]]),
        'albedo@daemon@turn':decode(term_to_binary(WithoutTitle))
    ),
    ?assertEqual(
        list_to_tuple([submission | Fields ++ [{some, <<"shown">>}, []]]),
        'albedo@daemon@turn':decode(term_to_binary(WithoutFiles))
    ).
