%%%-------------------------------------------------------------------
%%% @author tihon
%%% @copyright (C) 2014, <COMPANY>
%%% @doc  module for logic functions of worker, not to harden mc_worker module with them
%%%
%%% @end
%%% Created : 04. июн 2014 18:02
%%%-------------------------------------------------------------------
-module(mc_worker_logic).
-author("tihon").

-include("mongo_protocol.hrl").

%% API
-export([decode_responses/1, process_responses/2, cancel_watch/2, connect/1]).
-export([make_request/4, get_resp_fun/2]).


%% Make connection to database and return socket
-spec connect(proplists:proplist()) -> {ok, port()} | {error, inet:posix()}.
connect(Conf) ->
  Timeout = mc_utils:get_value(timeout, Conf, infinity),
  Host = mc_utils:get_value(host, Conf, "127.0.0.1"),
  Port = mc_utils:get_value(port, Conf, 27017),
  SslOpts = mc_utils:get_value(ssl_opts, Conf, []),
  SSL = mc_utils:get_value(ssl, Conf, false),
  case mc_utils:get_value(srv, Conf) of
    undefined -> do_connect(Host, Port, Timeout, SSL, SslOpts);
    Srv -> do_srv_connect(Srv, Timeout, SSL, SslOpts)
  end.

-spec make_request(gen_tcp:socket() | ssl:sslsocket(), atom(), mc_worker_api:database(), mongo_protocol:message()) ->
  {ok | {error, any()}, integer(), pos_integer()}.

make_request(Socket, NetModule, Database, Request) ->
  {Packet, Id} = encode_request(Database, Request),
  {NetModule:send(Socket, Packet), iolist_size(Packet), Id}.

decode_responses(Data) ->
  decode_responses(Data, []).

get_resp_fun(OpMsg, From) when is_record(OpMsg, op_msg_write_op); is_record(OpMsg, op_msg_command) ->
  process_op_msg_response(From).

-spec process_responses(Responses :: list(), RequestStorage :: map()) -> UpdStorage :: map().
process_responses(Responses, RequestStorage) ->
  lists:foldl(
    fun({Id, Response}, UReqStor) ->
      case maps:find(Id, UReqStor) of
        error ->
          UReqStor;
        {ok, {Ref, Timer, Fun}} ->
          cancel_watch(Ref, Timer),
          UpdReqStor = maps:remove(Id, UReqStor),
          try Fun(Response) % call on-response function
          catch _:_ -> ok
          end,
          UpdReqStor
      end
    end, RequestStorage, Responses).

cancel_watch(Ref, Timer) ->
  erlang:demonitor(Ref, [flush]),
  case Timer of
    undefined -> ok;
    _ -> erlang:cancel_timer(Timer)
  end.

%% @private
-spec encode_request(mc_worker_api:database(), mongo_protocol:message()) -> {iodata(), pos_integer()}.
encode_request(Database, Request) ->
  RequestId = mongo_id_server:request_id(),
  Payload = mongo_protocol:put_message(Database, Request, RequestId),
  {<<(byte_size(Payload) + 4):32/little, Payload/binary>>, RequestId}.

%% @private
decode_responses(<<Length:32/signed-little, Data/binary>>, Acc) when byte_size(Data) >= (Length - 4) ->
  PayloadLength = Length - 4,
  <<Payload:PayloadLength/binary, Rest/binary>> = Data,
  {Id, Response, <<>>} = mongo_protocol:get_reply(Payload),
  decode_responses(Rest, [{Id, Response} | Acc]);
decode_responses(Data, Acc) ->
  {lists:reverse(Acc), Data}.

process_op_msg_response(From) ->
  fun(#op_msg_response{} = OpMsg) ->
    gen_server:reply(From, OpMsg)
  end.

%% @private
do_connect(Host, Port, Timeout, true, Opts) ->
  {ok, _} = application:ensure_all_started(ssl),
  ssl:connect(Host, Port, [binary, {active, true}, {packet, raw},
                           {keepalive, true}, {nodelay, true}] ++ Opts, Timeout);
do_connect(Host, Port, Timeout, false, _) ->
  gen_tcp:connect(Host, Port, [binary, {active, true}, {packet, raw},
                               {keepalive, true}, {nodelay, true}], Timeout).

do_srv_connect(Srv, Timeout, SSL, SslOpts) ->
  {ok, Seeds} = mc_utils:get_srv_seeds(Srv),
  SeedNum = rand:uniform(length(Seeds)),
  {Host, Port} = lists:nth(SeedNum, Seeds),
  do_connect(Host, Port, Timeout, SSL, SslOpts).
