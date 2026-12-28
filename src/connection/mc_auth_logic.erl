%%%-------------------------------------------------------------------
%%% @author tihon
%%% @copyright (C) 2015, <COMPANY>
%%% @doc
%%%
%%% @end
%%% Created : 29. Mar 2015 6:50 PM
%%%-------------------------------------------------------------------
-module(mc_auth_logic).
-author("tihon").

-include("mongo_protocol.hrl").

-export([auth/5]).
-ifdef(TEST).
-export([compose_first_message/2, compose_second_message/6, verify_signature/2]).
-endif.

-define(SHA256, <<"SCRAM-SHA-256">>).
-define(SHA1, <<"SCRAM-SHA-1">>).

-spec auth(pid(), auto | scram_sha_256 | scram_sha_1 | binary(), binary(), binary(), binary()) -> true.
auth(Connection, Mechanism, Database, Login, Password) ->
  Hash = mechanism(Mechanism, Connection, Database, Login),
  Nonce = mc_utils:random_nonce(24),
  First = compose_first_message(Login, Nonce),
  Start = {<<"saslStart">>, 1, <<"mechanism">>, name(Hash),
    <<"payload">>, {bin, bin, <<?GS2_HEADER/binary, First/binary>>}, <<"autoAuthorize">>, 1},
  #{<<"conversationId">> := Id, <<"payload">> := {bin, bin, Challenge}} =
    command(Connection, Database, Start),
  {Signature, Final} = compose_second_message(Hash, Challenge, Login, Password, Nonce, First),
  #{<<"payload">> := {bin, bin, Payload}, <<"done">> := Done} =
    continue(Connection, Database, Id, Final),
  verify_signature(Signature, Payload),
  case Done of
    true -> true;
    false ->
      #{<<"done">> := true} = continue(Connection, Database, Id, <<>>),
      true
  end.

mechanism(auto, Connection, Database, Login) ->
  Hello = command(Connection, <<"admin">>,
    {<<"hello">>, 1, <<"saslSupportedMechs">>, <<Database/binary, ".", Login/binary>>}),
  case lists:member(?SHA256, maps:get(<<"saslSupportedMechs">>, Hello, [])) of
    true -> sha256;
    false -> sha
  end;
mechanism(M, _, _, _) when M =:= scram_sha_256; M =:= ?SHA256 -> sha256;
mechanism(M, _, _, _) when M =:= scram_sha_1; M =:= ?SHA1 -> sha;
mechanism(M, _, _, _) -> error({unsupported_auth_mechanism, M}).

name(sha256) -> ?SHA256;
name(sha) -> ?SHA1.

command(Connection, Database, Command) ->
  {true, Response} = mc_connection_man:database_command(Connection, Database, Command),
  Response.

continue(Connection, Database, Id, Payload) ->
  Command = {<<"saslContinue">>, 1, <<"conversationId">>, Id, <<"payload">>, {bin, bin, Payload}},
  #{<<"conversationId">> := Id} = command(Connection, Database, Command).

compose_first_message(Login, Nonce) ->
  <<"n=", (mc_utils:encode_name(Login))/binary, ",r=", Nonce/binary>>.

compose_second_message(Hash, Challenge, Login, Password, Nonce, First) ->
  #{<<"r">> := R, <<"s">> := Salt, <<"i">> := Count} = attributes(Challenge),
  Size = byte_size(Nonce),
  case R of
    <<Nonce:Size/binary, _, _/binary>> -> ok;
    _ -> error(invalid_scram_nonce)
  end,
  Iterations = binary_to_integer(Count),
  case Iterations >= 4096 of
    true -> ok;
    false -> error({invalid_scram_iteration_count, Iterations})
  end,
  Salted = salted_password(Hash, Login, Password, base64:decode(Salt), Iterations),
  Final = <<"c=", (base64:encode(?GS2_HEADER))/binary, ",r=", R/binary>>,
  AuthMessage = <<First/binary, ",", Challenge/binary, ",", Final/binary>>,
  ClientKey = crypto:mac(hmac, Hash, Salted, <<"Client Key">>),
  ClientSignature = crypto:mac(hmac, Hash, crypto:hash(Hash, ClientKey), AuthMessage),
  Proof = base64:encode(crypto:exor(ClientKey, ClientSignature)),
  ServerKey = crypto:mac(hmac, Hash, Salted, <<"Server Key">>),
  Signature = crypto:mac(hmac, Hash, ServerKey, AuthMessage),
  {Signature, <<Final/binary, ",p=", Proof/binary>>}.

salted_password(sha256, _, Password, Salt, Iterations) ->
  crypto:pbkdf2_hmac(sha256, mc_saslprep:prepare(Password), Salt, Iterations, 32);
salted_password(sha, Login, Password, Salt, Iterations) ->
  crypto:pbkdf2_hmac(sha, mc_utils:pw_hash(Login, Password), Salt, Iterations, 20).

verify_signature(Signature, Payload) ->
  Expected = base64:encode(Signature),
  case attributes(Payload) of
    #{<<"e">> := Error} -> error({scram_error, Error});
    #{<<"v">> := Value} when byte_size(Value) =:= byte_size(Expected) ->
      case crypto:hash_equals(Expected, Value) of
        true -> ok;
        false -> error(invalid_server_signature)
      end;
    _ -> error(invalid_server_signature)
  end.

attributes(Payload) ->
  lists:foldl(fun(Field, Acc) ->
    case binary:split(Field, <<"=">>) of
      [<<Key>>, Value] when Key =/= $m, not is_map_key(<<Key>>, Acc) -> Acc#{<<Key>> => Value};
      _ -> error(invalid_scram_attribute)
    end
  end, #{}, binary:split(Payload, <<",">>, [global])).
