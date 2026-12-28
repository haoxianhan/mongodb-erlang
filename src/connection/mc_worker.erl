-module(mc_worker).
-behaviour(gen_server).

-include("mongo_protocol.hrl").
-include_lib("kernel/include/logger.hrl").

-define(OP_MSG(Req), is_record(Request, 'op_msg_command'); is_record(Request, 'op_msg_write_op')).
-define(LOG_DEFAULT_DB, fun() -> ?LOG_INFO("Using default 'test' database", #{component => mongodb, subsystem => worker}), <<"test">> end).

-export([start_link/1, database/2, disconnect/1, hibernate/1]).
-export([
  init/1,
  handle_call/3,
  handle_cast/2,
  handle_info/2,
  terminate/2,
  code_change/3]).

-dialyzer({no_fail_call, get_op_msg_write_concern/1}).
%% init/1 is started via proc_lib:start_link/3 and hands off to gen_server:enter_loop/3,
%% so it returns ok via proc_lib:init_ack/1 rather than a standard gen_server init/1 tuple.
-dialyzer({no_behaviours, init/1}).

-record(state, {
  socket :: gen_tcp:socket() | ssl:sslsocket(),
  request_storage = #{} :: map(),
  buffer = <<>> :: binary(),
  conn_state :: conn_state(),
  hibernate_timer :: timer:tref() | reference() | undefined,
  next_req_fun :: fun(),
  net_module :: ssl | gen_tcp
}).

-spec start_link(proplists:proplist()) -> {ok, pid()}.
start_link(Options) ->
  proc_lib:start_link(?MODULE, init, [Options]).

%% Make worker to go into hibernate. Any next call will wake it.
%% It should be done if you have problems with memory while fetching > 64B binaries from db.
-spec hibernate(pid()) -> ok.
hibernate(#{pool := Worker}) ->
  hibernate(Worker);
hibernate(Worker) ->
  gen_server:cast(Worker, hibernate).

%% halt worker, close tcp connection
disconnect(Worker) ->
  gen_server:cast(Worker, halt).

%% select database
database(Worker, Database) ->
  gen_server:cast(Worker, {database, Database}).

init(Options) ->
  case mc_worker_logic:connect(Options) of
    {ok, Socket} ->
      ConnState = form_state(Options),
      try_register(Options),
      NetModule = get_set_opts_module(Options),
      NextReqFun = mc_utils:get_value(next_req_fun, Options, fun() -> ok end),
      proc_lib:init_ack({ok, self()}),
      gen_server:enter_loop(?MODULE, [],
        #state{socket = Socket, conn_state = ConnState, net_module = NetModule, next_req_fun = NextReqFun});
    Error ->
      proc_lib:init_ack(Error)
  end.

handle_call(NewState, _, State = #state{conn_state = OldState}) when is_record(NewState, conn_state) ->  % update state, return old
  {reply, {ok, OldState}, State#state{conn_state = NewState}};
handle_call(Request, From, State) when ?OP_MSG(Request) ->  % MongoDB OpMsg request
  process_op_msg_request(Request, From, State);
handle_call({stop, _}, _From, State) -> % stop request
  {stop, normal, ok, State}.

%% @hidden
handle_cast(halt, State) ->
  {stop, normal, State};
handle_cast({database, Database}, State = #state{conn_state = ConnState}) ->  % select another db
  {noreply, State#state{conn_state = ConnState#conn_state{database = Database}}};
handle_cast(hibernate, State) ->
  {noreply, State, hibernate};
handle_cast(_, State) ->
  {noreply, State}.

%% @hidden
handle_info({Net, _Socket, Data}, State = #state{request_storage = RequestStorage}) when Net =:= tcp; Net =:= ssl ->
  Buffer = <<(State#state.buffer)/binary, Data/binary>>,
  {Responses, Pending} = mc_worker_logic:decode_responses(Buffer),
  UReqStor = mc_worker_logic:process_responses(Responses, RequestStorage),
  UState = need_hibernate(byte_size(Buffer), State),
  {noreply, UState#state{buffer = Pending, request_storage = UReqStor}};
handle_info({NetR, _Socket}, State) when NetR =:= tcp_closed; NetR =:= ssl_closed ->
  ?LOG_INFO("MongoDB connection closed by server: ~p, socket: ~p", [NetR, State#state.socket], #{component => mongodb, subsystem => worker}),
  {stop, {shutdown, NetR}, State};
handle_info(hibernate, State) ->
  {noreply, State#state{hibernate_timer = undefined}, hibernate};
handle_info({NetR, _Socket, Reason}, State) when NetR =:= tcp_error; NetR =:= ssl_error ->
  {stop, Reason, State}.

%% @hidden
terminate(_, State = #state{net_module = NetModule}) ->
  try NetModule:close(State#state.socket)
  catch
    _:_ -> ok
  end.

%% @hidden
code_change(_Old, State, _Extra) ->
  {ok, State}.

process_op_msg_request(Request, From, State) ->
  #state{socket = Socket,
    request_storage = RequestStorage,
    conn_state = CS,
    net_module = NetModule,
    next_req_fun = Next} = State,
  Database = get_database(Request, CS),
  {ok, PacketSize, Id} = mc_worker_logic:make_request(Socket, NetModule, Database, Request),
  UState = need_hibernate(PacketSize, State),
  case get_op_msg_write_concern(Request) of
    {_, {<<"w">>, 0}} -> %no concern request
      Next(),
      {reply,
        #op_msg_response{response_doc = #{<<"ok">> => 1.0}},
        UState};
    _ ->  %ordinary request with response
      Next(),
      RespFun = mc_worker_logic:get_resp_fun(Request, From),  % save function, which will be called on response
      URStorage = RequestStorage#{Id => RespFun},
      {noreply, UState#state{request_storage = URStorage}}
  end.

get_op_msg_write_concern(#op_msg_write_op{extra_fields = ExtraFields}) ->
  case lists:keyfind(<<"writeConcern">>, 1, ExtraFields) of
    {_, WC} -> WC;
    _ -> not_found
  end;
get_op_msg_write_concern(#op_msg_command{command_doc = _Doc}) ->
  %% For op_msg_command, writeConcern is typically not in command_doc
  %% It would be in a separate field if needed
  %% Just return not_found to indicate no write concern found
  not_found.

%% @private
need_hibernate(Pack, State) when Pack < 64 -> State;  %no need in hibernate
need_hibernate(_, State = #state{hibernate_timer = undefined}) ->
  TRef = erlang:send_after(1000, self(), hibernate),
  State#state{hibernate_timer = TRef};
need_hibernate(_, State) -> State.  %timer already started

%% @private
%% Parses proplist to record
form_state(Options) ->
  Database = mc_utils:get_value(database, Options, <<"test">>),
  RMode = mc_utils:get_value(r_mode, Options, master),
  WMode = mc_utils:get_value(w_mode, Options, unsafe),
  #conn_state{database = Database, read_mode = RMode, write_mode = WMode}.

%% @private
%% Register this process if needed
try_register(Options) ->
  case lists:keyfind(register, 1, Options) of
    false -> ok;
    {_, Name} when is_atom(Name) -> register(Name, self());
    {_, RegFun} when is_function(RegFun) -> RegFun(self())
  end.

%% @private
get_set_opts_module(Options) ->
  case mc_utils:get_value(ssl, Options, false) of
    true -> ssl;
    false -> gen_tcp
  end.

%% @private
get_database(#op_msg_command{database = undefined}, ConnState) -> ConnState#conn_state.database;
get_database(#op_msg_write_op{database = undefined}, ConnState) -> ConnState#conn_state.database;
get_database(#op_msg_command{database = DB}, _) -> DB;
get_database(#op_msg_write_op{database = DB}, _) -> DB.
