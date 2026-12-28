-module(mc_runtime_test).
-include_lib("eunit/include/eunit.hrl").
-include("mongoc.hrl").

pool_lifecycle_test() ->
  {ok, _} = application:ensure_all_started(mongodb),
  {ok, Pool} = mc_pool_sup:start_pool([{size, 0}], []),
  Ref = monitor(process, Pool),
  exit(Pool, kill),
  receive {'DOWN', Ref, _, _, killed} -> ok end,
  ?assertEqual([], supervisor:which_children(mc_pool_sup)),
  ?assertEqual(ok, mc_pool_sup:stop_pool(Pool)).

seed_recovery_test() ->
  Tab = ets:new(servers, [set, {keypos, #mc_server.pid}]),
  State = #topology_state{servers = Tab},
  Host = <<"127.0.0.1:1">>,
  mc_topology_logics:init_seeds([Host], Tab, [], []),
  [#mc_server{pid = Old, mref = Ref}] = ets:tab2list(Tab),
  WithPrimary = State#topology_state{type = replicaSetWithPrimary},
  true = ets:update_element(Tab, Old, {#mc_server.type, rsPrimary}),
  gen_server:stop(Old),
  receive
    {'$gen_cast', {drop_server, Old}} -> error(lost_seed);
    {'DOWN', Ref, _, _, _} = Down ->
      ?assertMatch({noreply, #topology_state{type = replicaSetNoPrimary}}, mc_topology:handle_info(Down, WithPrimary))
  end,
  [#mc_server{pid = New, host = Host, mref = NewRef}] = ets:tab2list(Tab),
  ?assertNotEqual(Old, New),
  true = ets:update_element(Tab, New, {#mc_server.type, rsPrimary}),
  Watch = monitor(process, New),
  ?assertMatch({noreply, #topology_state{type = replicaSetNoPrimary}},
               mc_topology:handle_cast({drop_server, New}, WithPrimary)),
  receive {'DOWN', Watch, _, _, normal} -> ok end,
  receive {'DOWN', NewRef, _, _, _} -> error(stale_monitor) after 0 -> ok end,
  {noreply, State} = mc_topology:handle_cast({monitor_ismaster, New, #{}, 1}, State),
  {noreply, State} = mc_topology:handle_cast({server_to_unknown, Old}, State),
  ?assertEqual([], ets:tab2list(Tab)).
