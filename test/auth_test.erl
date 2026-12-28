%%%-------------------------------------------------------------------
%%% @author tihon
%%% @copyright (C) 2015, <COMPANY>
%%% @doc
%%%
%%% @end
%%% Created : 13. Apr 2015 9:47
%%%-------------------------------------------------------------------
-module(auth_test).
-author("tihon").

-define(ANS_1_EXPECTED, <<"c=biws,r=fyko+d2lbbFgONRv9qkxdawLHo+Vgk7qvUOKUwuWLIWg4l/9SraGMHEE,p=MC2T8BvbmWRckDw8oWl5IVghwCY=">>).

-include("mongo_protocol.hrl").
-include_lib("eunit/include/eunit.hrl").

%% https://github.com/mongodb/specifications/blob/master/source/auth/auth.rst#scram-sha-1
auth_test() ->
  User = <<"user">>,
  Password = <<"pencil">>,
  Random = <<"fyko+d2lbbFgONRv9qkxdawL">>,
  FirstMessage = mc_auth_logic:compose_first_message(User, Random),
  Message = <<?GS2_HEADER/binary, FirstMessage/binary>>,
  ?assertEqual(<<"n,,n=user,r=fyko+d2lbbFgONRv9qkxdawL">>, Message),

  FirstResponce = <<"r=fyko+d2lbbFgONRv9qkxdawLHo+Vgk7qvUOKUwuWLIWg4l/9SraGMHEE,s=rQ9ZY3MntBeuP3E1TDVC4w==,i=10000">>,
  {Signature,  SecondMessage} = mc_auth_logic:compose_second_message(sha, FirstResponce, User, Password, Random, FirstMessage),
  ?assertEqual(?ANS_1_EXPECTED, SecondMessage),

  SecondResponce = <<"v=UMWeI25JD1yNYZRMpZ4VHvhZ9e0=">>,
  ?assertEqual(ok, mc_auth_logic:verify_signature(Signature, SecondResponce)).

% RFC 7677, section 3.
sha256_test() ->
  Nonce = <<"rOprNGfwEbeRWgbNEkqO">>,
  First = mc_auth_logic:compose_first_message(<<"user">>, Nonce),
  Challenge = <<"r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096">>,
  {Signature, Final} = mc_auth_logic:compose_second_message(
    sha256, Challenge, <<"user">>, <<"pencil">>, Nonce, First),
  ?assertEqual(<<"c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=">>, Final),
  ?assertEqual(ok, mc_auth_logic:verify_signature(Signature, <<"v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=">>)),
  ?assertError(invalid_server_signature,
    mc_auth_logic:verify_signature(<<0:256>>, <<"v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=">>)),
  ?assertError(invalid_scram_nonce,
    mc_auth_logic:compose_second_message(sha256, Challenge, <<"user">>, <<"pencil">>, <<"other">>, First)).

saslprep_test() ->
  ?assertEqual(<<"IX">>, mc_saslprep:prepare(<<"I", 16#AD/utf8, "X">>)),
  ?assertEqual(<<"a IX">>, mc_saslprep:prepare(<<16#AA/utf8, 16#A0/utf8, 16#2168/utf8>>)),
  ?assertError(invalid_saslprep, mc_saslprep:prepare(<<7>>)),
  ?assertError(invalid_saslprep, mc_saslprep:prepare(<<16#221/utf8>>)),
  ?assertError(invalid_saslprep, mc_saslprep:prepare(<<16#627/utf8, "1">>)),
  ?assertError(invalid_saslprep, mc_saslprep:prepare(<<255>>)).

negotiation_and_cleanup_test_() ->
  Sha1 = <<"SCRAM-SHA-1">>,
  Sha256 = <<"SCRAM-SHA-256">>,
  Cases = [
    {[], #{<<"saslSupportedMechs">> => [Sha1, Sha256]}, Sha256},
    {[], #{<<"saslSupportedMechs">> => [Sha1]}, Sha1},
    {[], #{}, Sha1},
    {[{auth_mechanism, scram_sha_256}], skip, Sha256},
    {[{auth_mechanism, scram_sha_1}], skip, Sha1},
    {[{auth_mechanism, Sha256}], skip, Sha256},
    {[{auth_mechanism, Sha1}], skip, Sha1}
  ],
  [?_test(rejected_auth(Options, Hello, Expected)) || {Options, Hello, Expected} <- Cases].

rejected_auth(Options, Hello, Expected) ->
  {ok, _} = application:ensure_all_started(mongodb),
  {ok, Listener} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127,0,0,1}}]),
  {ok, Port} = inet:port(Listener),
  Parent = self(),
  Register = fun(Pid) -> Parent ! {worker, Pid} end,
  Args = [{port, Port}, {register, Register}, {database, <<"data">>},
    {auth_source, users}, {login, <<"user">>}, {password, <<"pencil">>} | Options],
  {Client, Ref} = spawn_monitor(fun() ->
    Result = try mc_worker_api:connect(Args) catch error:Reason:Stack -> {'EXIT', {Reason, Stack}} end,
    Parent ! {result, Result},
    %% Keep the caller alive so its exit cannot clean up the linked worker.
    receive stop -> ok after 4000 -> error(timeout) end
  end),
  try
    {ok, Socket} = gen_tcp:accept(Listener, 2000),
    Worker = receive {worker, Pid} -> Pid after 2000 -> error(no_worker) end,
    Monitor = monitor(process, Worker),
    case Hello of
      skip -> ok;
      _ ->
        {HelloId, #{<<"hello">> := 1, <<"saslSupportedMechs">> := <<"users.user">>}} = request(Socket),
        respond(Socket, HelloId, Hello#{<<"ok">> => 1.0})
    end,
    {Id, #{<<"saslStart">> := 1, <<"mechanism">> := Expected, <<"$db">> := <<"users">>}} = request(Socket),
    Failure = #{<<"ok">> => 0.0, <<"code">> => 18, <<"errmsg">> => <<"Authentication failed">>},
    respond(Socket, Id, Failure),
    receive
      {result, Result} -> ?assertMatch({'EXIT', {{error, #op_msg_response{response_doc = Failure}}, [_ | _]}}, Result)
    after 2000 -> error(no_result)
    end,
    receive {'DOWN', Monitor, process, Worker, normal} -> ok after 2000 -> error(worker_leaked) end,
    ?assertEqual({error, closed}, gen_tcp:recv(Socket, 0, 2000))
  after
    Client ! stop,
    demonitor(Ref, [flush]),
    gen_tcp:close(Listener)
  end.

request(Socket) ->
  {ok, <<Size:32/little>>} = gen_tcp:recv(Socket, 4, 2000),
  {ok, <<Id:32/little, 0:32, 2013:32/little, 0:32, 0, Body/binary>>} = gen_tcp:recv(Socket, Size - 4, 2000),
  {Doc, <<>>} = bson_binary:get_map(Body),
  {Id, Doc}.

respond(Socket, Id, Doc) ->
  Body = bson_binary:put_document(Doc),
  ok = gen_tcp:send(Socket, <<(21 + byte_size(Body)):32/little, 1:32/little, Id:32/little,
    2013:32/little, 0:32, 0, Body/binary>>).
