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

election_test() ->
  Tab = ets:new(servers, [set, {keypos, #mc_server.pid}]),
  A = self(),
  B = spawn(fun() -> receive done -> ok end end),
  Hosts = [<<"a:1">>, <<"b:1">>],
  Ref = make_ref(),
  ets:insert(Tab, [#mc_server{pid = A, host = hd(Hosts), mref = Ref},
                   #mc_server{pid = B, host = lists:last(Hosts)}]),
  Report = fun(Pid, V, E, RTT, State) ->
    Doc = #{<<"ismaster">> => true, <<"secondary">> => false, <<"setName">> => <<"rs">>,
            <<"hosts">> => Hosts, <<"setVersion">> => V, <<"electionId">> => E},
    {noreply, Next} = mc_topology:handle_cast({monitor_ismaster, Pid, Doc, RTT}, State),
    Next
  end,
  S1 = Report(A, 1, 1, 10, #topology_state{servers = Tab}),
  S2 = Report(A, 1, 1, 20, S1),
  S3 = Report(A, 1, 1, 32, S2),
  ?assertEqual(16.0, ets:lookup_element(Tab, A, #mc_server.rtt)),
  S4 = Report(B, 2, 2, 10, S3),
  ?assertMatch([#mc_server{type = unknown, mref = Ref}], ets:lookup(Tab, A)),
  S4 = Report(A, 1, 3, 10, S4),
  S4 = Report(A, 2, 1, 10, S4),
  ?assertEqual(rsPrimary, ets:lookup_element(Tab, B, #mc_server.type)),
  B ! done.

request_check_test() ->
  Tab = ets:new(servers, [set, {keypos, #mc_server.pid}]),
  ets:insert(Tab, #mc_server{pid = self()}),
  mc_topology:handle_cast(update_topology, #topology_state{servers = Tab}),
  receive {'$gen_cast', request_check} -> ok after 0 -> error(missing_check) end.

failed_probe_disconnects_test() ->
  {ok, _} = application:ensure_all_started(mongodb),
  {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}]),
  {ok, Port} = inet:port(Listen),
  {ok, Monitor} = mc_monitor:start_link(self(), self(), {"127.0.0.1", Port},
                                        [{minHeartbeatFrequencyMS, 60000}], []),
  try
    {ok, Peer} = gen_tcp:accept(Listen, 2000),
    {ok, <<Length:32/little, Id:32/little>>} = gen_tcp:recv(Peer, 8, 2000),
    {ok, _} = gen_tcp:recv(Peer, Length - 8, 2000),
    Doc = bson_binary:put_document({<<"ok">>, 0, <<"code">>, 42}),
    Size = 21 + byte_size(Doc),
    ok = gen_tcp:send(Peer, <<Size:32/little, 1:32/little, Id:32/little, 2013:32/little,
                              0:32, 0, Doc/binary>>),
    receive {'$gen_cast', {server_to_unknown, _}} -> ok after 2000 -> error(no_failure) end,
    ?assertEqual({error, closed}, gen_tcp:recv(Peer, 0, 2000))
  after
    mc_monitor:stop(Monitor),
    gen_tcp:close(Listen)
  end.

partial_election_test() ->
  E1 = {<<1:96>>},
  E2 = {<<2:96>>},
  Cases = [
    {17, {1, E1}, {undefined, E2}, rsPrimary},
    {17, {1, E2}, {2, E1}, unknown},
    {17, {undefined, E1}, {1, E1}, rsPrimary},
    {17, {1, E1}, {undefined, E1}, unknown},
    {17, {2, undefined}, {1, E1}, rsPrimary},
    {17, {1, E1}, {2, undefined}, unknown},
    {16, {1, E2}, {2, undefined}, rsPrimary},
    {16, {2, E1}, {1, E2}, unknown},
    {16, {undefined, E2}, {1, E1}, rsPrimary},
    {16, {1, undefined}, {1, E1}, rsPrimary},
    {16, {1, E1}, {1, undefined}, unknown}
  ],
  lists:foreach(fun check_election/1, Cases).

check_election({Wire, {MaxV, MaxE}, {V, E}, Expected}) ->
  Tab = ets:new(servers, [set, {keypos, #mc_server.pid}]),
  Host = <<"a:1">>,
  ets:insert(Tab, #mc_server{pid = self(), host = Host}),
  State = #topology_state{servers = Tab, setVersion = MaxV, maxElectionId = MaxE},
  Doc = #{<<"ismaster">> => true, <<"secondary">> => false, <<"setName">> => <<"rs">>,
          <<"hosts">> => [Host], <<"maxWireVersion">> => Wire, <<"setVersion">> => V, <<"electionId">> => E},
  mc_topology:handle_cast({monitor_ismaster, self(), Doc, 1}, State),
  ?assertEqual(Expected, ets:lookup_element(Tab, self(), #mc_server.type)),
  ets:delete(Tab).
