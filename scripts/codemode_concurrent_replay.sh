#!/usr/bin/env bash
# Run from a checkout with a current bin/loom-exec and codemode seed.
set -euo pipefail
reference=""
if [[ $# -eq 1 ]]; then
  reference="$(cd "$1/build/dev/erlang" && pwd)"
  test -f "$reference/client/ebin/client@codemode_live_test.beam"
fi
cd "$(dirname "$0")/../packages/client"
gleam build --warnings-as-errors
# Both versions use the same helper, seed and working directory. Each round
# starts a fresh VM so neither side inherits warmed modules from the other.
run_round() {
  echo "variant=$1"
  ROUND="$2" erl +S 4 -noshell -pa "$3"/*/ebin -eval '
  %% Load only the identical fixture over either production build.
  {module, client@codemode_live_test} = code:load_abs(
    filename:absname("build/dev/erlang/client/ebin/client@codemode_live_test")),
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
  Run(list_to_integer(os:getenv("ROUND"))),
  halt().'

}

for round in 1 2 3 4 5 6; do
  if [[ -n "$reference" && $((round % 2)) == 1 ]]; then
    run_round baseline "$round" "$reference"
  fi
  run_round candidate "$round" build/dev/erlang
  if [[ -n "$reference" && $((round % 2)) == 0 ]]; then
    run_round baseline "$round" "$reference"
  fi
done
