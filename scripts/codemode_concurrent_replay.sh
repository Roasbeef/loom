#!/usr/bin/env bash
# Run from a checkout with a current bin/loom-exec and codemode seed.
set -euo pipefail
cd "$(dirname "$0")/../packages/client"
gleam build --warnings-as-errors
erl +S 4 -noshell -pa build/dev/erlang/*/ebin -eval '
  Run = fun(N) ->
    Parent = self(),
    Jobs = [spawn_monitor(fun() ->
      receive go -> ok end,
      Result = client@codemode_live_test:replay_search(),
      Parent ! {self(), Result}
    end) || _ <- lists:seq(1,3)],
    Start = erlang:monotonic_time(millisecond),
    [P ! go || {P,_} <- Jobs],
    Results = [receive
      {P, R} -> R;
      {_, Ref, process, P, Reason} -> error({worker_failed, Reason})
    after 650000 -> error(timeout) end || {P,Ref} <- Jobs],
    Drain = erlang:monotonic_time(millisecond) - Start,
    io:format("round=~p tool_ms=~w drained_ms=~p hashes=~p~n",
      [N, [T || {T,_} <- Results], Drain, [H || {_,H} <- Results]])
  end,
  lists:foreach(Run, lists:seq(1,5)),
  halt().'
