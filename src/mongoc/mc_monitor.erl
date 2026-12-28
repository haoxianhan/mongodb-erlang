%%%-------------------------------------------------------------------
%%% @author Alexander Hudich (alttagil@gmail.com)
%%% @copyright (C) 2015, Alexander Hudich
%%% @doc
%%% mongoc internal module for monitoring one mongodb server and providing information to a topology module
%%% @end
%%%-------------------------------------------------------------------
-module(mc_monitor).
-author("alttagil@gmail.com").

-behaviour(gen_server).

%% API
-export([start_link/5, next_loop/1, update_type/2, stop/1]).

%% gen_server callbacks
-export([init/1,
  handle_call/3,
  handle_cast/2,
  handle_info/2,
  terminate/2,
  code_change/3]).


-define(SERVER, ?MODULE).

-record(state,
{
  type,
  host,
  port,
  topology,
  server,
  topology_opts,
  worker_opts,
  pool,
  connect_to = 20000,
  heartbeatF = 10000,
  minHeartbeatF = 1000,
  timer,
  last_check,
  requested = false,
  backoff = 0
}).

%%%===================================================================
%%% API
%%%===================================================================

start_link(Topology, Server, HostPort, Topts, Wopts) ->
  gen_server:start_link(?MODULE, [Topology, Server, HostPort, Topts, Wopts], []).

stop(undefined) -> ok;
stop(Pid) ->
  gen_server:cast(Pid, halt).


%%%===================================================================
%%% gen_server callbacks
%%%===================================================================

init([Topology, Server, {Host, Port}, Topts, Wopts]) ->
  process_flag(trap_exit, true),
  ConnectTimeoutMS = proplists:get_value(connectTimeoutMS, Topts, 20000),
  HeartbeatFrequencyMS = proplists:get_value(heartbeatFrequencyMS, Topts, 10000),
  MinHeartbeatFrequencyMS = proplists:get_value(minHeartbeatFrequencyMS, Topts, 1000),
  gen_server:cast(self(), loop),
  {ok, #state{host = Host, port = Port, topology = Topology, server = Server,
    topology_opts = Topts, worker_opts = Wopts, connect_to = ConnectTimeoutMS,
    heartbeatF = HeartbeatFrequencyMS, minHeartbeatF = max(1, MinHeartbeatFrequencyMS)}}.

terminate(_Reason, _State) ->
  ok.

code_change(_OldVsn, State, _Extra) ->
  {ok, State}.


update_type(undefined, _) -> ok;
update_type(Pid, Type) -> gen_server:cast(Pid, {update_type, Type}).


%%%===================================================================
%%% Handlers
%%%===================================================================
handle_call(_Request, _From, State) ->
  {reply, ok, State}.

handle_cast({update_type, Type}, State) ->
  {noreply, State#state{type = Type}};
handle_cast(loop, State) ->
  {noreply, loop(State)};
handle_cast(loopn, State = #state{requested = true}) ->
  {noreply, State};
handle_cast(loopn, State = #state{timer = Timer, minHeartbeatF = Min}) ->
  Elapsed = erlang:monotonic_time(millisecond) - State#state.last_check,
  Remaining = max(0, Min - Elapsed),
  case erlang:read_timer(Timer) of
    Left when is_integer(Left), Left > Remaining ->
      erlang:cancel_timer(Timer),
      {noreply, schedule(Remaining, State#state{requested = true})};
    _ -> {noreply, State}
  end;
handle_cast(halt, State) ->
  {stop, normal, State};
handle_cast(_Request, State) ->
  {noreply, State}.

handle_info({timeout, Ref, check}, State = #state{timer = Ref}) ->
  {noreply, loop(State#state{requested = false})};
handle_info({'EXIT', Pid, _Reason}, State = #state{server = Pid}) ->
  {stop, normal, State};
handle_info(_Info, State) ->
  {noreply, State}.


%%%===================================================================
%%% Internal functions
%%%===================================================================

%% @private
next_loop(undefined) -> ok;
next_loop(Pid) ->
  gen_server:cast(Pid, loopn).

schedule(Delay, State) ->
  State#state{timer = erlang:start_timer(Delay, self(), check)}.

loop(Previous = #state{host = Host, port = Port, topology = Topology, server = Server,
    connect_to = Timeout, heartbeatF = HB, minHeartbeatF = Min, worker_opts = WOpts}) ->
  State = Previous#state{last_check = erlang:monotonic_time(millisecond)},
  Args = form_args(Host, Port, Timeout, WOpts),
  try check(Args, Server) of
    Result ->
      gen_server:cast(Topology, Result),
      schedule(max(Min, HB), State#state{backoff = 0})
  catch
    _:_ ->
      gen_server:cast(Topology, {server_to_unknown, Server}),
      Delay = max(Min, min(HB, 2 * State#state.backoff)),
      schedule(Delay, State#state{backoff = Delay})
  end.

check(ConnectArgs, Server) ->
  {ok, Conn} = mc_worker_api:connect(ConnectArgs),
  try
    Start = erlang:monotonic_time(millisecond),
    {true, IsMaster} = mc_worker_api:command(Conn, bson:document([{hello, 1}])),
    {monitor_ismaster, Server, IsMaster, erlang:monotonic_time(millisecond) - Start}
  after
    mc_worker_api:disconnect(Conn)
  end.

form_args(Host, Port, Timeout, WorkerArgs) ->
  case mc_utils:get_value(ssl, WorkerArgs, false) of
    true -> [{host, Host}, {port, Port}, {timeout, Timeout}, {ssl, true},
      {ssl_opts, mc_utils:get_value(ssl_opts, WorkerArgs, [])}];
    false -> [{host, Host}, {port, Port}, {timeout, Timeout}]
  end.

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

retry_test() ->
  State = #state{host = "127.0.0.1", port = 0, topology = self(), server = self(),
                 worker_opts = [], heartbeatF = 15000, minHeartbeatF = 10000},
  First = loop(State),
  ?assertEqual(10000, First#state.backoff),
  erlang:cancel_timer(First#state.timer),
  Second = loop(First),
  ?assertEqual(15000, Second#state.backoff),
  Elapsed = Second#state{last_check = erlang:monotonic_time(millisecond) - 8000},
  {noreply, Requested} = handle_cast(loopn, Elapsed),
  ?assert(erlang:read_timer(Requested#state.timer) =< 2000),
  ?assert(Requested#state.requested),
  ?assertEqual({noreply, Requested}, handle_cast(loopn, Requested)),
  erlang:cancel_timer(Requested#state.timer).
-endif.
