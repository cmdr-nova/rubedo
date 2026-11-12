-module(albedo_colab_auth).
%% Google Colab sign-in and the account the kernel's `colab` binding asks for. The Google mechanics are albedo_google_oauth's.

-export([exchange/3, account/1, client_id/0, signed_in/1]).

-define(USERINFO_URL, "https://www.googleapis.com/oauth2/v1/userinfo?alt=json").

client_id() ->
    {app, _, Id, _, _} = 'albedo@harness@extensions@colab@accounts':app(),
    Id.

exchange(Code, Redirect, Progress) ->
    {app, Name, Id, Secret, TokenUrl} = 'albedo@harness@extensions@colab@accounts':app(),
    App = #{name => Name, client_id => Id, client_secret => Secret},
    case albedo_google_oauth:exchange(App, TokenUrl, Code, Redirect) of
        {ok, #{<<"access">> := Access} = Tokens} ->
            Progress(<<"getting user info">>),
            Email = albedo_google_oauth:email(?USERINFO_URL, Access),
            {ok, maps:merge(Email, Tokens#{<<"type">> => <<"oauth">>})};
        {error, _} = Error ->
            Error
    end.

%% {Access, Email} of the selected account (else the first), the token
%% refreshed and saved under the credential lock. The refresh token stays here.
signed_in(Home) ->
    'albedo@harness@extensions@colab@accounts':signed_in(Home).

%% How /login lists a stored Colab account.
account(Credential) when is_map(Credential) ->
    Email =
        case maps:get(<<"email">>, Credential, <<>>) of
            <<_, _/binary>> = Email0 -> Email0;
            _ -> <<"google-colab account">>
        end,
    Selected = maps:get(<<"selected">>, Credential, false) =:= true,
    {account, Email, Email, <<>>, Selected};
account(_) ->
    {account, <<"colab">>, <<"colab">>, <<>>, false}.
