%%%-------------------------------------------------------------------
%%% @author tihon
%%% @copyright (C) 2018, <COMPANY>
%%% @doc
%%%
%%% @end
%%% Created : 25. Aug 2018 17:50
%%%-------------------------------------------------------------------
-module(switch_db_SUITE).
-author("tihon").

%% API
-export([]).
-include_lib("common_test/include/ct.hrl").
-include_lib("eunit/include/eunit.hrl").

-include("mongo_protocol.hrl").


-compile([export_all, nowarn_export_all]).

all() ->
  [
    use_different_dbs_on_one_connection,
    explicit_cursor_database
  ].

init_per_suite(Config) ->
  application:ensure_all_started(mongodb),
  [{database, <<"test">>} | Config].

end_per_suite(_Config) ->
  ok.

init_per_testcase(Case, Config) ->
  Database = ?config(database, Config),
  %% Try to connect with auth first, fall back to no auth if it fails
  AuthResult = try mc_worker_api:connect(mc_test_utils:mongo_connect_opts([
                     {database, Database}, {login, <<"user">>}, {password, <<"test">>}, {w_mode, safe}
                   ]))
               catch
                 _:_ -> auth_failed
               end,
  Connection = case AuthResult of
    {ok, Conn} -> Conn;
    _ ->
      %% Auth failed, try without credentials
      {ok, Conn} = mc_worker_api:connect(mc_test_utils:mongo_connect_opts([{database, Database}, {w_mode, safe}])),
      Conn
  end,
  [{connection, Connection}, {collection, mc_test_utils:collection(?MODULE, Case)} | Config].

end_per_testcase(_Case, Config) ->
  Connection = ?config(connection, Config),
  Collection = ?config(collection, Config),
  {true, _} = mc_worker_api:delete(Connection, Collection, #{}).

%% Tests
use_different_dbs_on_one_connection(Config) ->
  Connection = ?config(connection, Config),
  Collection = ?config(collection, Config),

  NationalTeams = [
    #{<<"name">> => <<"Mets">>,
      <<"home">> => #{<<"city">> => <<"New York">>, <<"state">> => <<"NY">>},
      <<"league">> => <<"National">>},
    #{<<"name">> => <<"Phillies">>,
      <<"home">> => #{<<"city">> => <<"Philadelphia">>, <<"state">> => <<"PA">>},
      <<"league">> => <<"National">>}
  ],
  AmericanTeams = [
    #{<<"name">> => <<"Yankees">>,
      <<"home">> => #{<<"city">> => <<"New York">>, <<"state">> => <<"NY">>},
      <<"league">> => <<"American">>},
    #{<<"name">> => <<"Red Sox">>,
      <<"home">>=> #{<<"city">> => <<"Boston">>, <<"state">> => <<"MA">>},
      <<"league">> => <<"American">>}
  ],

  {{true, _}, _} = mc_worker_api:insert(Connection, Collection, NationalTeams),
  {ok, NationalTeamsCur} = mc_worker_api:find(Connection, Collection, #{}, #{projector => #{<<"_id">> => false}}),
  NationalTeamsFound = mc_cursor:rest(NationalTeamsCur),
  ?assertEqual(NationalTeams, NationalTeamsFound),

  % switch database and check it
  ok = mc_worker_api:database(Connection, <<"other_test">>),
  [] = mc_worker_api:find(Connection, Collection, #{}, #{projector => #{<<"_id">> => false}}), % no data in another db
  % insert data and check it
  {{true, _}, _} = mc_worker_api:insert(Connection, Collection, AmericanTeams),
  {ok, AmericanTeamsCur} = mc_worker_api:find(Connection, Collection, #{}, #{projector => #{<<"_id">> => false}}),
  AmericanTeamsFound = mc_cursor:rest(AmericanTeamsCur),
  ?assertEqual(AmericanTeams, AmericanTeamsFound),
  % switch back and check
  ok = mc_worker_api:database(Connection, <<"test">>),
  {ok, StillOnlyNationalTeamsCur} = mc_worker_api:find(Connection, Collection, #{}, #{projector => #{<<"_id">> => false}}),
  NationalTeamsFound3 = mc_cursor:rest(StillOnlyNationalTeamsCur),
  ?assertEqual(NationalTeams, NationalTeamsFound3),

  Config.

explicit_cursor_database(Config) ->
  Conn = ?config(connection, Config),
  Coll = <<(?config(collection, Config))/binary, ".events">>,
  Default = ?config(database, Config),
  Other = <<"other_test">>,
  try
    lists:foreach(fun(DB) ->
      Docs = [#{<<"marker">> => DB, <<"_id">> => N} || N <- lists:seq(1, 10)],
      {true, #{<<"n">> := 10}} = mc_worker_api:command(DB, Conn, {<<"insert">>, Coll, <<"documents">>, Docs})
    end, [Default, Other]),
    #{<<"marker">> := Default} = mc_worker_api:find_one(Conn, Coll, #{}),
    #{<<"marker">> := Other} = mc_worker_api:find_one(Conn, Coll, #{}, #{}, Other),
    {ok, Cursor} = mc_worker_api:find(Conn, Coll, #{}, #{batchsize => 2}, Other),
    check_batches_and_close(Conn, Cursor, Other, Coll),
    {ok, Implicit} = mc_worker_api:find(Conn, Coll, #{}, #{batchsize => 2}),
    ok = mc_worker_api:database(Conn, Other),
    check_batches_and_close(Conn, Implicit, Default, Coll)
  after
    mc_worker_api:database(Conn, Default),
    [mc_worker_api:command(DB, Conn, {<<"drop">>, Coll}) || DB <- [Default, Other]]
  end.

check_batches_and_close(Conn, Cursor, DB, Coll) ->
  lists:foreach(fun(_) ->
    [#{<<"marker">> := DB}, #{<<"marker">> := DB}] = mc_cursor:next_batch(Cursor)
  end, lists:seq(1, 3)),
  %% Capture the live server cursor ID before the asynchronous close.
  {state, _, _, Id, _, _, _, _} = sys:get_state(Cursor),
  ?assertNotEqual(0, Id),
  Ref = monitor(process, Cursor),
  ok = mc_cursor:close(Cursor),
  receive
    {'DOWN', Ref, process, Cursor, normal} -> ok
  after 5000 -> ct:fail(cursor_close_timeout)
  end,
  {true, #{<<"cursorsNotFound">> := [Id]}} =
    mc_worker_api:command(DB, Conn, {<<"killCursors">>, Coll, <<"cursors">>, [Id]}).
