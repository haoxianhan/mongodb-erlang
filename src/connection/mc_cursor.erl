-module(mc_cursor).

-behaviour(gen_server).

-include("mongo_protocol.hrl").

-export([
  next/1, next/2,
  rest/1, rest/2,
  take/2, take/3,
  foldl/4, foldl/5,
  map/3,
  next_batch/1, next_batch/2,
  close/1
]).

-export([
  with_pool/3,
  start_link/5,
  start_link/6
]).


-export([
  init/1,
  handle_call/3,
  handle_cast/2,
  handle_info/2,
  terminate/2,
  code_change/3
]).

-dialyzer({no_match, handle_call/3}).

-record(state, {
  connection :: mc_worker_api:connection() | atom() | {pid(), pid(), pid(), atomics:atomics_ref()},
  collection :: colldb(),
  cursor :: integer(),
  batchsize :: integer(),
  batch :: [bson:document()],
  monitor :: reference(),
  database :: database()
}).


-spec next(pid()) -> error | {} | {bson:document()}.
next(Cursor) ->
  next(Cursor, cursor_default_timeout()).

-spec next(pid(), timeout()) -> error | {} | {bson:document()}.
next(Cursor, Timeout) ->
  try gen_server:call(Cursor, {next, Timeout}, Timeout)
  catch
    exit:{normal, _} -> error;
    exit:{noproc, _} -> error
  end.

-spec next_batch(pid()) -> error | {} | {bson:document()}.
next_batch(Cursor) ->
  next_batch(Cursor, cursor_default_timeout()).

-spec next_batch(pid(),timeout()) -> error | {} | {bson:document()}.
next_batch(Cursor, Timeout) ->
  try gen_server:call(Cursor, {next_batch, Timeout}, Timeout)
  catch
    exit:{normal, _} -> error;
    exit:{noproc, _} -> error
  end.

-spec rest(pid()) -> [bson:document()] | {} | error.
rest(Cursor) ->
  rest(Cursor, cursor_default_timeout()).

-spec rest(pid(), timeout()) -> [bson:document()] | {} | error.
rest(Cursor, Timeout) ->
  try gen_server:call(Cursor, {rest, infinity, Timeout}, Timeout)
  catch
    exit:{normal, _} -> error;
    exit:{noproc, _} -> error
  end.

-spec take(pid(), non_neg_integer()) -> [bson:document()] | {} | error.
take(Cursor, Limit) ->
  take(Cursor, Limit, cursor_default_timeout()).

-spec take(pid(), non_neg_integer(), timeout()) -> [bson:document()] | {} | error.
take(Cursor, Limit, Timeout) ->
  try gen_server:call(Cursor, {rest, Limit, Timeout}, Timeout)
  catch
    exit:{normal, _} -> error;
    exit:{noproc, _} -> error
  end.

cursor_default_timeout() ->
  application:get_env(mongodb, cursor_timeout, infinity).

-spec foldl(fun((bson:document(), term()) -> term()), term(), pid(), non_neg_integer() | infinity) -> term().
foldl(Fun, Acc, Cursor, Max) ->
  foldl(Fun, Acc, Cursor, Max, cursor_default_timeout()).

-spec foldl(fun((bson:document(), term()) -> term()), term(), pid(), non_neg_integer() | infinity, timeout()) -> term().
foldl(_Fun, Acc, _Cursor, 0, _Timeout) ->
  Acc;
foldl(Fun, Acc, Cursor, infinity, Timeout) ->
  case rest(Cursor, Timeout) of
    error -> Acc;
    Docs -> lists:foldl(Fun, Acc, Docs)
  end;
foldl(Fun, Acc, Cursor, Max, Timeout) ->
  case next(Cursor, Timeout) of
    error -> Acc;
    {} -> Acc;
    {Doc} -> foldl(Fun, Fun(Doc, Acc), Cursor, Max - 1, Timeout)
  end.

-spec map(fun((bson:document()) -> term()), pid(), non_neg_integer()) -> [term()].
map(Fun, Cursor, Max) ->
  lists:reverse(foldl(fun(Doc, Acc) ->
    [Fun(Doc) | Acc]
                      end, [], Cursor, Max)).

-spec close(pid()) -> ok.
close(Cursor) ->
  gen_server:cast(Cursor, halt).

%% The callback receives a bare worker PID. A cursor consumed inside the
%% callback must reuse the checkout to avoid blocking on a size-one pool.
with_pool(Pool, Worker, Fun) ->
  Key = {?MODULE, Worker},
  Lease = atomics:new(1, []),
  put(Key, {Pool, Lease}),
  try Fun()
  after
    atomics:put(Lease, 1, 1),
    erase(Key)
  end.

start_link(Connection, Collection, Cursor, BatchSize, Batch) ->
  start_link(Connection, Collection, Cursor, BatchSize, Batch, undefined).
start_link(Connection, Collection, Cursor, BatchSize, Batch, DB) ->
  Route = case get({?MODULE, Connection}) of
    undefined -> Connection;
    {Pool, Lease} -> {Connection, Pool, self(), Lease}
  end,
  gen_server:start_link(?MODULE, [self(), Route, Collection, Cursor, BatchSize, Batch, DB], []).


%% @hidden
init([Owner, Connection, Collection, Cursor, BatchSize, Batch,DB]) ->
  process_flag(trap_exit, true),
  Monitor = erlang:monitor(process, Owner),
  {ok, #state{
    connection = Connection,
    collection = Collection,
    cursor = Cursor,
    batchsize = BatchSize,
    batch = format_batch(Batch),
    monitor = Monitor,
    database = DB
  }}.

%% @hidden
handle_call({next, Timeout}, _From, State) ->
  case next_i(State, Timeout) of
    {{}, UpdatedState} ->
      {stop, normal, {}, UpdatedState};
    {Reply, UpdatedState} ->
      {reply, Reply, UpdatedState}
  end;
handle_call({rest, infinity, Timeout}, _From, State) ->
  {Docs, UpdatedState} = rest_i(State, infinity, Timeout),
  {stop, normal, Docs, UpdatedState};
handle_call({rest, Limit, Timeout}, _From, State) ->
  case rest_i(State, Limit, Timeout) of
    {{}, UpdatedState} ->
      {stop, normal, {}, UpdatedState};
    {Reply, UpdatedState} ->
      {reply, Reply, UpdatedState}
  end;
handle_call({next_batch, Timeout}, _From, State = #state{batchsize = Limit}) ->
  case rest_i(State, Limit, Timeout) of
    {{}, UpdatedState} ->
      {stop, normal, {}, UpdatedState};
    {Reply, UpdatedState} ->
      {reply, Reply, UpdatedState}
  end.

%% @hidden
handle_cast(halt, State) ->
  {stop, normal, State};
handle_cast(_, State) ->
  {noreply, State}.

%% @hidden
handle_info({'DOWN', Monitor, process, _, _}, #state{monitor = Monitor} = State) ->
  {stop, normal, State};
handle_info(_, State) ->
  {noreply, State}.

%% @hidden
terminate(_, #state{cursor = 0}) -> ok;
terminate(_, #state{connection = Connection} = State) ->
  try request(Connection, kill_command(State), 5000) of
    _ -> ok
  catch
    _:_ -> ok
  end.

request({Worker, Pool, Owner, Lease}, Command, Timeout) ->
  Result = case is_process_alive(Owner) andalso atomics:get(Lease, 1) =:= 0 of
    true -> leased_request(Worker, Owner, Lease, Command);
    false -> lease_expired
  end,
  case Result of
    lease_expired -> poolboy:transaction(Pool, fun(Pid) -> request(Pid, Command, Timeout) end, Timeout);
    _ -> Result
  end;
request(Connection, Command, _) ->
  mc_connection_man:request_worker(Connection, Command).

%% An overflow worker may disappear on checkin before it sees the lease.
%% Only cleanup is safe to repeat after an ambiguous transport failure.
leased_request(Worker, Owner, Lease, Command) ->
  try mc_connection_man:request_leased(Worker, Owner, Lease, Command)
  catch
    exit:Reason:Stack ->
      case Command#op_msg_command.command_doc of
        [{<<"killCursors">>, _} | _] -> lease_expired;
        _ -> erlang:raise(exit, Reason, Stack)
      end
  end.

kill_command(#state{database = DB, collection = Collection, cursor = Cursor}) ->
  #op_msg_command{database = DB, command_doc = [{<<"killCursors">>, Collection}, {<<"cursors">>, [Cursor]}]}.

%% @hidden
code_change(_Old, State, _Extra) ->
  {ok, State}.

%% @private
next_i(#state{batch = [Doc | Rest]} = State, _Timeout) ->
  {{Doc}, State#state{batch = Rest}};
next_i(#state{batch = [], cursor = 0} = State, _Timeout) ->
  {{}, State};
next_i(#state{batch = [], connection = Connection} = State, Timeout) ->
  Result = request(Connection, get_more(State), Timeout),
  case Result of
    #{<<"cursor">>:=#{<<"id">>:=NewCursorId,<<"nextBatch">>:=Batch},<<"ok">>:=1.0} ->
      next_i(State#state{cursor = NewCursorId, batch = Batch}, Timeout);
    _ ->
      erlang:error({error_unexpected_cursor_result, Result})
  end.

%% @private
rest_i(State, infinity, Timeout) ->
  rest_i(State, -1, Timeout);
rest_i(State, Limit, Timeout) when is_integer(Limit) ->
  {Docs, UpdatedState} = rest_i(State, [], Limit, Timeout),
  {lists:reverse(Docs), UpdatedState}.

%% @private
rest_i(State, Acc, 0, _Timeout) ->
  {Acc, State};
rest_i(State, Acc, Limit, Timeout) ->
  case next_i(State, Timeout) of
    {{}, UpdatedState} -> {Acc, UpdatedState};
    {{Doc}, UpdatedState} ->
      rest_i(UpdatedState, [Doc | Acc], Limit - 1, Timeout)
  end.

%% @private
format_batch([#{<<"cursor">> := #{<<"firstBatch">> := Batch}}]) -> Batch;
format_batch(Reply) -> Reply.

get_more(#state{database = DB, collection = Coll, cursor = Id, batchsize = Size}) ->
  #op_msg_command{database = DB, command_doc = [{<<"getMore">>, Id},
    {<<"collection">>, Coll}, {<<"batchSize">>, Size}]}.

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

pooled_cleanup_test() ->
  Parent = self(),
  Pool = spawn_link(fun() ->
    receive {'$gen_call', Checkout, {checkout, _, true}} -> gen_server:reply(Checkout, self())
    after 1000 -> error(missing_checkout) end,
    receive
      {'$gen_call', From, {deadline, _, #op_msg_command{command_doc = [{<<"killCursors">>, _} | _]}}} ->
        gen_server:reply(From, #op_msg_response{response_doc = #{<<"ok">> => 0, <<"code">> => 13435}})
    after 1000 -> error(missing_kill)
    end,
    receive {'$gen_cast', {checkin, _}} -> Parent ! checked_in
    after 1000 -> error(missing_checkin) end,
    receive stop -> ok after 5000 -> ok end
  end),
  Owner = spawn(fun() -> receive stop -> ok after 5000 -> ok end end),
  Ref = monitor(process, Owner),
  exit(Owner, kill),
  receive {'DOWN', Ref, process, Owner, killed} -> ok after 1000 -> error(owner_alive) end,
  Route = {self(), Pool, Owner, atomics:new(1, [])},
  State = #state{connection = Route, collection = <<"items">>, cursor = 42, batch = [], batchsize = 1},
  try
    ?assertEqual(ok, terminate(normal, State)),
    receive checked_in -> ok after 1000 -> error(missing_checkin) end,
    ?assertExit({timeout, {gen_server, call, [Pool, {checkout, _, true}, 0]}}, next_i(State, 0))
  after
    Pool ! stop
  end.

cursor_namespace_test() ->
  DB = <<"other">>,
  Coll = <<"items.events">>,
  State = #state{database = DB, collection = Coll, cursor = 42, batchsize = 2},
  ?assertMatch(#op_msg_command{database = DB, command_doc = [{<<"getMore">>, 42}, {<<"collection">>, Coll} | _]},
    get_more(State)),
  ?assertMatch(#op_msg_command{database = DB, command_doc = [{<<"killCursors">>, Coll}, {<<"cursors">>, [42]}]},
    kill_command(State)).
-endif.
