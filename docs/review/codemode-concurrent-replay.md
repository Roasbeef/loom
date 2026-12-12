# Concurrent Code Mode searches, December 11, 2026

In a live profile, three greps started together and finished within 79 ms.
The tool result took 48.17 s. Most of the delay came before the satellite
ledger opened and after it closed. Pickglass saw recursive file copying
and deletion. The cause of the host's sudden slowdown remains unknown.

## Fixed workload

Run `make binaries codemode-seed` in the candidate checkout. In a second
checkout of the baseline, run `cd packages/client && gleam build`. From
the candidate root run the following command with the baseline client
directory as its argument.

```sh
scripts/codemode_concurrent_replay.sh /path/to/baseline/packages/client
```

Each round releases three workers in one fresh VM. They run independent
workspaces with the same helper, seed and test module. Each real jailed
program runs glob, grep, stat and line reads. The fixture checks counts,
content, hidden files, escaping links, invalid regex handling and the
presence of a manifest hash. A missing prerequisite fails the replay.
Build paths vary, so the hashes can differ. The Code Mode end-to-end test
compares dependency bytes with the seed and checks repeat builds at a
fixed path.

## Results

On macOS with Gleam 1.19.2, baseline `a634468d5` has the production code
of `3487eac3b`. Candidate `44fdde8c0` uses private seed clones, transfers
compiled modules into the artifact and retires daemon builds in the
background. The runner alternated which version went first. Tool columns
show the median of three workers in milliseconds. Drain includes fixture
setup, all three results, background deletion and fixture teardown.

| Round | Baseline tool | Candidate tool | Baseline drain | Candidate drain |
| --- | ---: | ---: | ---: | ---: |
| 1 | 1601 | 902 | 1682 | 1369 |
| 2 | 1435 | 883 | 1499 | 1320 |
| 3 | 1421 | 962 | 1487 | 1428 |
| 4 | 1413 | 902 | 1477 | 1361 |
| 5 | 1440 | 954 | 1504 | 1419 |
| 6 | 1390 | 893 | 1456 | 1343 |

Across 18 results per version the median fell from 1428.5 to 902 ms
(1.58x). Median round duration fell from 1493 to 1365 ms (8.6%).
All 36 results passed. The replay does not reproduce the live machine's
earlier filesystem load or establish a production latency bound.

## Diagnosing a slow run

Set `LOOM_CODEMODE_TIMING=1` in the host environment before starting a
replay or daemon. OTP notice logs group phase durations in microseconds
by execution PID. Look for `prepare`, `compile` (waiting for the broker's
compiler result), `products`, `launch` (dispatch), `execution` (including
the wait for the satellite), `teardown` and, on a successful handoff,
`cleanup`. Keep timing disabled for comparisons. The satellite call log
separates individual capability calls from the surrounding wait.

Each workspace has three retirement slots. A busy slot stays untouched,
including one left behind by a process or machine crash. If all three
are occupied, the caller deletes its build inline. Check for stale
`.codemode/.retiring-*` directories when cleanup stays synchronous.
