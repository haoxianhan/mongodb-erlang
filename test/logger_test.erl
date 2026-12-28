-module(logger_test).

-include("mongo_protocol.hrl").
-include("mongoc.hrl").
-include_lib("eunit/include/eunit.hrl").

%% OTP logger handler callback
-export([log/2]).

log(LogEvent, #{config := #{test_pid := Pid}}) ->
  Pid ! {log_event, LogEvent},
  ok.

put_message_error_logs_with_protocol_metadata_test() ->
  with_log_handler([mongo_protocol], fun() ->
    OpMsg = #op_msg_command{command_doc = #{<<"invalid">> => self()}},
    ?assertError({put_message_failed, _, OpMsg},
                 mongo_protocol:put_message(<<"test">>, OpMsg, 1)),
    assert_log(protocol, error)
  end).

mc_worker_tcp_closed_logs_with_worker_metadata_test() ->
  with_log_handler([mc_worker], fun() ->
    with_loopback_worker(fun(Worker, ServerSock, MRef) ->
      ok = gen_tcp:close(ServerSock),
      Event = assert_log(worker, info, Worker),
      ?assertEqual({shutdown, tcp_closed}, await_down(MRef, Worker)),
      ?assertMatch({_, [tcp_closed, _]}, maps:get(msg, Event))
    end)
  end).

%% Intentionally exercises the synthetic ssl_closed branch in mc_worker:handle_info/2
%% on a live loopback worker without requiring a full TLS handshake/certificate setup.
mc_worker_ssl_closed_logs_with_worker_metadata_test() ->
  with_log_handler([mc_worker], fun() ->
    with_loopback_worker(fun(Worker, _ServerSock, MRef) ->
      Worker ! {ssl_closed, make_ref()},
      Event = assert_log(worker, info, Worker),
      ?assertEqual({shutdown, ssl_closed}, await_down(MRef, Worker)),
      ?assertMatch({_, [ssl_closed, _]}, maps:get(msg, Event))
    end)
  end).

mongoc_get_pool_error_logs_with_mongoc_metadata_test() ->
  with_log_handler([mongoc], fun() ->
    Tab = ets:new(logger_test_servers, [set, public, {keypos, 2}]),
    MockTopology = spawn(fun() -> mock_topology_loop(Tab) end),
    try
      ?assertEqual({error, timeout}, mongoc:transaction(MockTopology, fun(_) -> ok end)),
      assert_log(mongoc, error)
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
assert_log(Subsystem, Level) ->
  assert_log(Subsystem, Level, self()).

assert_log(Subsystem, Level, Pid) ->
  receive
    {log_event, #{meta := #{component := mongodb, subsystem := Subsystem, pid := Pid}} = Event} ->
      ?assertEqual(Level, maps:get(level, Event)),
      %% OTP's default handler drops events ignored by all its filters.
      ?assertEqual(Event, logger_filters:domain(Event, {log, undefined, []})),
      Event
  after 2000 ->
    error({missing_log, Subsystem, Level})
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
