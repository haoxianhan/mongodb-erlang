-module(logger_test).

-include("mongo_protocol.hrl").
-include("mongoc.hrl").
-include_lib("eunit/include/eunit.hrl").

%% OTP logger handler callback
-export([log/2]).

log(LogEvent, #{config := #{test_pid := Pid}}) ->
  Pid ! {log_event, LogEvent},
  ok.

put_message_error_logs_with_protocol_domain_test() ->
  with_log_handler([mongo_protocol], fun() ->
    OpMsg = #op_msg_command{command_doc = #{<<"invalid">> => self()}},
    ?assertError({put_message_failed, _, OpMsg},
                 mongo_protocol:put_message(<<"test">>, OpMsg, 1)),
    Event = receive_domain_event([mongodb, protocol]),
    ?assertEqual(error, maps:get(level, Event)),
    ?assertMatch(#{domain := [mongodb, protocol]}, maps:get(meta, Event))
  end).

mc_worker_tcp_closed_logs_with_worker_domain_test() ->
  with_log_handler([mc_worker], fun() ->
    FakeSocket = make_ref(),
    State = mock_worker_state(FakeSocket, gen_tcp),
    ?assertEqual({stop, {shutdown, tcp_closed}, State},
                 mc_worker:handle_info({tcp_closed, FakeSocket}, State)),
    Event = receive_domain_event([mongodb, worker]),
    ?assertEqual(info, maps:get(level, Event)),
    ?assertMatch(#{domain := [mongodb, worker]}, maps:get(meta, Event))
  end).

mc_worker_ssl_closed_logs_with_worker_domain_test() ->
  with_log_handler([mc_worker], fun() ->
    FakeSocket = make_ref(),
    State = mock_worker_state(FakeSocket, ssl),
    ?assertEqual({stop, {shutdown, ssl_closed}, State},
                 mc_worker:handle_info({ssl_closed, FakeSocket}, State)),
    Event = receive_domain_event([mongodb, worker]),
    ?assertEqual(info, maps:get(level, Event)),
    ?assertMatch(#{domain := [mongodb, worker]}, maps:get(meta, Event))
  end).

mongoc_get_pool_error_logs_with_mongoc_domain_test() ->
  with_log_handler([mongoc], fun() ->
    Tab = ets:new(logger_test_servers, [set, public, {keypos, 2}]),
    MockTopology = spawn(fun() -> mock_topology_loop(Tab) end),
    try
      ?assertEqual({error, timeout}, mongoc:transaction(MockTopology, fun(_) -> ok end)),
      Event = receive_domain_event([mongodb, mongoc]),
      ?assertEqual(error, maps:get(level, Event)),
      ?assertMatch(#{domain := [mongodb, mongoc]}, maps:get(meta, Event))
    after
      exit(MockTopology, kill),
      ets:delete(Tab)
    end
  end).

%% @private
with_log_handler(Modules, Fun) ->
  HandlerId = logger_test_capture_handler,
  PrevLevels = [{M, logger:get_module_level(M)} || M <- Modules],
  ok = logger:add_handler(HandlerId, ?MODULE, #{
    level => all,
    config => #{test_pid => self()}
  }),
  ok = logger:set_module_level(Modules, info),
  try
    Fun()
  after
    _ = logger:remove_handler(HandlerId),
    lists:foreach(
      fun({M, []}) -> logger:unset_module_level(M);
         ({M, [{M, Level}]}) -> logger:set_module_level(M, Level)
      end,
      PrevLevels)
  end.

%% @private
receive_domain_event(ExpectedDomain) ->
  receive
    {log_event, #{meta := #{domain := ExpectedDomain}} = Event} ->
      Event;
    {log_event, _Other} ->
      receive_domain_event(ExpectedDomain)
  after 1000 ->
    ?assert(false)
  end.

%% @private
%% Mirrors the private #state{} record layout in mc_worker.erl.
mock_worker_state(Socket, NetModule) ->
  {state, Socket, #{}, <<>>, #conn_state{database = <<"test">>}, undefined, fun() -> ok end, NetModule}.

%% @private
mock_topology_loop(Tab) ->
  receive
    {'$gen_call', From, get_state} ->
      State = #topology_state{
        self = self(),
        servers = Tab,
        type = unknown,
        topology_opts = [{serverSelectionTimeoutMS, 10}]
      },
      gen_server:reply(From, State),
      mock_topology_loop(Tab);
    {'$gen_call', From, get_state_part} ->
      gen_server:reply(From, {Tab, unknown, 200}),
      mock_topology_loop(Tab);
    {'$gen_cast', _} ->
      mock_topology_loop(Tab)
  end.
