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
    with_loopback_worker(fun(Worker, ServerSock, MRef) ->
      ok = gen_tcp:close(ServerSock),
      Event = receive_domain_event([mongodb, worker], Worker),
      ?assertEqual({shutdown, tcp_closed}, await_down(MRef, Worker)),
      ?assertEqual(info, maps:get(level, Event)),
      ?assertMatch(#{domain := [mongodb, worker]}, maps:get(meta, Event)),
      ?assertMatch({_, [tcp_closed, _]}, maps:get(msg, Event))
    end)
  end).

%% Intentionally exercises the synthetic ssl_closed branch in mc_worker:handle_info/2
%% on a live loopback worker without requiring a full TLS handshake/certificate setup.
mc_worker_ssl_closed_logs_with_worker_domain_test() ->
  with_log_handler([mc_worker], fun() ->
    with_loopback_worker(fun(Worker, _ServerSock, MRef) ->
      Worker ! {ssl_closed, make_ref()},
      Event = receive_domain_event([mongodb, worker], Worker),
      ?assertEqual({shutdown, ssl_closed}, await_down(MRef, Worker)),
      ?assertEqual(info, maps:get(level, Event)),
      ?assertMatch(#{domain := [mongodb, worker]}, maps:get(meta, Event)),
      ?assertMatch({_, [ssl_closed, _]}, maps:get(msg, Event))
    end)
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
      PrevLevels),
    flush_log_events()
  end.

%% @private
flush_log_events() ->
  receive
    {log_event, _} -> flush_log_events()
  after 0 ->
    ok
  end.

%% @private
receive_domain_event(ExpectedDomain) ->
  receive_domain_event(ExpectedDomain, any).

%% @private
receive_domain_event(ExpectedDomain, ExpectedPid) ->
  Deadline = erlang:monotonic_time(millisecond) + 2000,
  receive_domain_event_until(ExpectedDomain, ExpectedPid, Deadline).

%% @private
receive_domain_event_until(ExpectedDomain, ExpectedPid, Deadline) ->
  Remaining = max(0, Deadline - erlang:monotonic_time(millisecond)),
  receive
    {log_event, #{meta := #{domain := ExpectedDomain} = Meta} = Event} ->
      case ExpectedPid =:= any orelse maps:get(pid, Meta, undefined) =:= ExpectedPid of
        true -> Event;
        false -> retry_or_fail(ExpectedDomain, ExpectedPid, Deadline)
      end;
    {log_event, _Other} ->
      retry_or_fail(ExpectedDomain, ExpectedPid, Deadline)
  after Remaining ->
    ?assert(false)
  end.

%% @private
retry_or_fail(ExpectedDomain, ExpectedPid, Deadline) ->
  case erlang:monotonic_time(millisecond) < Deadline of
    true -> receive_domain_event_until(ExpectedDomain, ExpectedPid, Deadline);
    false -> ?assert(false)
  end.

%% @private
with_loopback_worker(Fun) ->
  {ok, _} = application:ensure_all_started(mongodb),
  OldTrap = process_flag(trap_exit, true),
  try
    {ok, ListenSock} = gen_tcp:listen(0, [
      binary,
      {active, false},
      {reuseaddr, true},
      {ip, {127, 0, 0, 1}}
    ]),
    try
      {ok, Port} = inet:port(ListenSock),
      {ok, Worker} = mc_worker:start_link([
        {host, "127.0.0.1"},
        {port, Port},
        {database, <<"test">>},
        {use_legacy_protocol, false}
      ]),
      MRef = erlang:monitor(process, Worker),
      try
        {ok, ServerSock} = gen_tcp:accept(ListenSock, 2000),
        try
          Fun(Worker, ServerSock, MRef)
        after
          _ = gen_tcp:close(ServerSock)
        end
      after
        stop_worker(Worker, MRef),
        drain_exit(Worker)
      end
    after
      _ = gen_tcp:close(ListenSock)
    end
  after
    process_flag(trap_exit, OldTrap)
  end.

%% @private
await_down(MRef, Worker) ->
  receive
    {'DOWN', MRef, process, Worker, Reason} ->
      Reason
  after 2000 ->
    ?assert(false)
  end.

%% @private
stop_worker(Worker, MRef) ->
  case erlang:is_process_alive(Worker) of
    true ->
      exit(Worker, kill),
      receive
        {'DOWN', MRef, process, Worker, _} -> ok
      after 2000 -> ok
      end;
    false ->
      erlang:demonitor(MRef, [flush])
  end.

%% @private
drain_exit(Pid) ->
  receive
    {'EXIT', Pid, _} -> ok
  after 2000 ->
    ok
  end.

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
