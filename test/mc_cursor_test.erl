-module(mc_cursor_test).

-include_lib("eunit/include/eunit.hrl").

rest_closes_after_partial_take_test() ->
  First = #{i => 1},
  Rest = [#{i => 2}, #{i => 3}],
  {ok, Cursor} = mc_cursor:start_link(self(), collection, 0, 3, [First | Rest]),
  ?assertEqual([First], mc_cursor:take(Cursor, 1)),
  assert_rest_closes(Cursor, Rest).

rest_closes_after_exact_take_test() ->
  Doc = #{i => 1},
  {ok, Cursor} = mc_cursor:start_link(self(), collection, 0, 1, [Doc]),
  ?assertEqual([Doc], mc_cursor:take(Cursor, 1)),
  assert_rest_closes(Cursor, []).

reads_queued_behind_rest_test() ->
  Docs = [#{i => 1}],
  {ok, Cursor} = mc_cursor:start_link(self(), collection, 0, 1, Docs),
  %% Queue every call before rest can stop the cursor, so none can see noproc.
  ok = sys:suspend(Cursor),
  First = spawn_monitor(fun() -> ?assertEqual(Docs, mc_cursor:rest(Cursor)) end),
  await_queued(Cursor, 1),
  Count = fun(_, Acc) -> Acc + 1 end,
  Reads = [{fun mc_cursor:next/1, error},
           {fun mc_cursor:next_batch/1, error},
           {fun mc_cursor:rest/1, error},
           {fun(C) -> mc_cursor:take(C, 1) end, error},
           {fun(C) -> mc_cursor:foldl(Count, 7, C, infinity) end, 7}],
  Others = [spawn_monitor(fun() -> ?assertEqual(Expected, Read(Cursor)) end)
            || {Read, Expected} <- Reads],
  await_queued(Cursor, 1 + length(Others)),
  ok = sys:resume(Cursor),
  lists:foreach(fun({Pid, Ref}) -> assert_normal_exit(Pid, Ref) end, [First | Others]).

await_queued(Cursor, Count) ->
  case process_info(Cursor, message_queue_len) of
    {message_queue_len, Count} -> ok;
    {message_queue_len, Len} when Len < Count ->
      erlang:yield(),
      await_queued(Cursor, Count)
  end.

assert_rest_closes(Cursor, Expected) ->
  Ref = monitor(process, Cursor),
  ?assertEqual(Expected, mc_cursor:rest(Cursor, 1000)),
  assert_normal_exit(Cursor, Ref).

assert_normal_exit(Pid, Ref) ->
  receive
    {'DOWN', Ref, process, Pid, Reason} -> ?assertEqual(normal, Reason)
  after 1000 ->
    error({process_still_alive, Pid})
  end.
