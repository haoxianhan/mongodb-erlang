% Wire protocol message types (records)

-ifndef(MONGO_PROTOCOL).
-define(MONGO_PROTOCOL, true).

-define(GS2_HEADER, <<"n,,">>).

-type colldb() :: collection() | {database(), collection()}.
-type collection() :: binary() | atom(). % without db prefix
-type database() :: binary() | atom().
-type command() :: insert | update | delete.


%% read
-record('query', {
  database :: database(),  % overrides connection's database
  collection :: colldb(),
  slaveok = false :: boolean(),
  skip = 0 :: mc_worker_api:skip(),
  batchsize = 0 :: mc_worker_api:batchsize(),
  selector :: mc_worker_api:selector(),
  projector = #{} :: mc_worker_api:projector()
}).

-record(op_msg_write_op, {
  command :: command(),
  collection :: colldb(),
  database :: undefined | mc_worker_api:database(),
  extra_fields = [] :: bson:document() | nonempty_list({binary(),any()}),
  documents_name = <<"documents">> :: bson:utf8(),
  documents = [] :: any()
}).

-record(op_msg_response, {
  response_doc :: map()
}).

-record(op_msg_command, {
  database :: undefined | mc_worker_api:database(),
  command_doc :: bson:document() | nonempty_list({binary(),any()}) | map()
}).

-record(conn_state, {
          write_mode = unsafe :: mc_worker_api:write_mode(),
          read_mode = master :: mc_worker_api:read_mode(),
          database :: mc_worker_api:database()
}).
-type conn_state() :: #conn_state{}.

-endif.
