-module(op_msg_SUITE).

-include("mongo_protocol.hrl").
-include_lib("common_test/include/ct.hrl").
-include_lib("eunit/include/eunit.hrl").

-compile([export_all, nowarn_export_all]).

%%====================================================================
%% CT Callbacks
%%====================================================================

all() ->
  [
    test_hello_command_with_op_msg,
    test_commands_work_with_op_msg,
    test_bson_document_formats
  ].

init_per_suite(Config) ->
  application:ensure_all_started(mongodb),
  [{database, <<"test">>} | Config].

end_per_suite(_Config) ->
  ok.

init_per_testcase(_Case, Config) ->
  Config.

end_per_testcase(_Case, _Config) ->
  ok.

%%====================================================================
%% Test Cases
%%====================================================================

%% Test that hello command works with op_msg protocol
test_hello_command_with_op_msg(Config) ->
  Database = ?config(database, Config),

  {ok, Conn} = mc_worker_api:connect(mc_test_utils:mongo_connect_opts([
    {database, Database}
  ])),

  %% Execute hello command
  {true, Result} = mc_worker_api:command(Conn, bson:document([{hello, 1}])),

  %% Verify response contains expected fields
  ?assert(maps:is_key(<<"ok">>, Result)),
  ?assertEqual(1.0, maps:get(<<"ok">>, Result)),
  ?assert(maps:is_key(<<"maxWireVersion">>, Result)),

  mc_worker_api:disconnect(Conn),
  ok.

test_commands_work_with_op_msg(Config) ->
  Database = ?config(database, Config),

  {ok, Conn} = mc_worker_api:connect(mc_test_utils:mongo_connect_opts([{database, Database}])),

  %% Test ping command
  {true, PingResult} = mc_worker_api:command(Conn, bson:document([{ping, 1}])),
  ?assertEqual(1.0, maps:get(<<"ok">>, PingResult)),

  %% Test insert and find
  Collection = <<"test_protocol_collection">>,
  TestDoc = #{<<"test">> => <<"value">>, <<"timestamp">> => erlang:system_time(second)},

  {{true, _}, _} = mc_worker_api:insert(Conn, Collection, TestDoc),

  Found = mc_worker_api:find_one(Conn, Collection, #{}),
  ?assert(is_map(Found)),
  ?assert(maps:is_key(<<"test">>, Found)),
  ?assertEqual(<<"value">>, maps:get(<<"test">>, Found)),

  %% Cleanup
  mc_worker_api:delete(Conn, Collection, #{}),
  mc_worker_api:disconnect(Conn),
  ok.

%% Test various BSON document formats
test_bson_document_formats(Config) ->
  Database = ?config(database, Config),

  {ok, Conn} = mc_worker_api:connect(mc_test_utils:mongo_connect_opts([{database, Database}])),

  %% Test command with tuple BSON document
  TupleDoc = bson:document([{ping, 1}]),
  ?assert(is_tuple(TupleDoc)),
  {true, Result1} = mc_worker_api:command(Conn, TupleDoc),
  ?assertEqual(1.0, maps:get(<<"ok">>, Result1)),

  %% Exercise the ordered field list accepted by the OP_MSG encoder.
  ListDoc = [{<<"ping">>, 1}],
  Result2 = mc_connection_man:request_worker(Conn, #op_msg_command{command_doc = ListDoc}),
  ?assertEqual(1.0, maps:get(<<"ok">>, Result2)),

  mc_worker_api:disconnect(Conn),
  ok.
