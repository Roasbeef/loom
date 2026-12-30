# Deterministic simulation

The simulation runner is a randomized crash and fault tester for the
orchestration plane. From one integer seed it generates a **script** (what
the session is asked to do) and a **schedule** (what goes wrong while it
does it). It runs the script twice over the real supervision tree, once
without faults and once with the schedule, holds the results to a set of
named checks, and prints the seed when one breaks.

The runner replaced the interleave harness, which proved convergence by
enumeration: five scripted scenarios, killed at every commit boundary,
forty-two crashed runs, all convergent. That list was written by hand. As
a result, the deferred poll, compaction, the structural summary, and
navigation were never crash-tested at all, and a steer could never race a
live effect because every steer was admitted before the run started. The
runner replaces the hand-written list with a generator.

## Seed, script, schedule, verdict

A run of the runner is four steps.

```
  seed ──split──▶ script      what the session is asked to do
       └─split──▶ schedule    what goes wrong while it does it

  script + no faults ──▶ the fault-free run
  script + schedule  ──▶ the faulted run
                         │
                         ▼
                     the checks
```

The split between script and schedule is what makes the checks
meaningful. A script is semantic: which settlement each assistant turn
produces, what each tool returns, whether the context overflows or a
threshold trips, when the user steers or aborts, and which operations run
on the strand. A schedule is a list of faults, and every fault in the
taxonomy is *transparent* by definition: it must not change what the
session ends up having done. Anything that legitimately changes the
outcome belongs in the script, so it happens in the fault-free run too and
cannot be mistaken for damage. That is why "the same script converges to
the same place under every schedule" is a claim worth checking rather than
a tautology with exceptions.

Both runs use the real supervision tree, the real writer, the real strand
driver, and the real machine over an in-memory session. The provider and
the hooks are scripted, the storage record is wrapped, and each tool call
runs through the real executor service over fake helpers (see "The effect
plane" below).

## Keying, and why it is not a counter

Nothing in a script is keyed by a counter. A provider script that answered
"the third request I see" would answer differently after a crash, and the
two runs would be comparing different conversations.

Instead, each scripted response is keyed by a durable position:

- A generation request is answered by the **phase** of its projected
  context: how many assistant messages it contains, and whether it
  contains a compaction summary. Once any summary is present,
  `script.settle_for` answers with the op's `post` settlement regardless
  of the message count. Errored, aborted, and deferred responses
  never enter a projection, so a synthetic settlement written by recovery
  leaves the phase unchanged. That property is what makes phase a stable
  key.
- A tool execution is answered by its scripted call id, and call ids are
  unique within a script.
- Interventions name durable positions too (`during turn 2`, `during call
  t00write`, `at the terminal commit`), never dispatch ordinals. Each
  fires once per session, under a claim held by a process outside the
  tree.

Interventions triggered at the terminal commit are the one case that fires
from inside the writer rather than from an effect. They are never waited
for, because admission calls back into that same writer and awaiting one
would deadlock it. Only cancellation is generated there. A steer or
follow-up at that boundary fires after the terminal transaction is already
durable, so the operation it would attach to no longer exists and
admission can only be refused. Because it fires asynchronously, in a
script with a second operation it could also attach to that operation
instead, which is a race with no property behind it. The DSL still
expresses such an intervention, and the pinned corpus uses it, because the
runner must stay correct under it; the generator does not draw it.

A `during turn` or `during call` intervention is triggered live from
inside an effect, but it no longer fires from one:

1. The effect that reaches the trigger asks whether the script has
   anything due there.
2. If it does, the effect registers the trigger with the control actor and
   blocks.
3. The runner's drive loop drains that queue on every pass and performs
   the admission itself.
4. The runner releases the effect once it reports the admission durable.

The block still makes the steer land before the settlement that follows
it. The process that carries the admission, however, is now the runner's,
never the effect's. That is the fix: no fault in the taxonomy targets the
runner, so a `RestartStrand` that reaps the effect waiting on the release
cannot take the admission down with it (see "What this does not cover"
below for what this closed).

Faults, unlike scripts, may use ordinals, because a fault need not mean
the same thing twice; only the outcome must stay the same.
Commit-indexed faults name a global commit ordinal counted across writer
restarts, so "kill after commit 7" survives the tree rebooting.
Effect-indexed faults name a dispatch ordinal counted the same way.

## Simulated time

Nothing in a simulated session sleeps to make time pass. One logical
clock is shared by everything that reads time: the storage backend's
commit timestamps, the strand driver, the effect scripts, and id minting.
Components therefore cannot drift apart the way they do when each carries
its own real clock. The clock moves only when the runner moves it, and it
moves in one step, to the earliest registered deadline.

Deadlines come from a seam added to the effect record for this purpose:

```gleam
pub type Timers {
  Timers(after: fn(Int, fn() -> Nil) -> Nil)
}
```

`effects.real_timers()` waits on a short-lived process and is what
production wiring passes. The simulation's implementation files the
deadline in the clock's timer wheel instead. The strand driver's two
delayed wakeups, the checkpoint poll and the retry wait, go through this
seam. A dropped wake costs liveness only: every deadline the driver sets
is a hint, and the durable state it re-reads on the next pass determines
what actually happens. Firing a wake early is equally safe, which is what
lets the runner treat quiescence as permission to advance the clock.

Quiescence is observed, not computed. The runner subscribes to the
writer's committed events, and while they arrive the session is working
and the clock stays put. When a millisecond passes with no event, the
session is either waiting for a deadline or inside an effect. Advancing
the clock releases the first and costs the second one wasted planning
pass.

The stall allowance measures consecutive silence, not the lifetime of an
operation. Every committed event replenishes it. Charging commits against
the same allowance would let a healthy multi-commit run exhaust the budget
while making durable progress, so Linux scheduler load would produce
intermittent `run/terminated` failures that pass on immediate replay.

The runner detects that a run has finished the same way, with one extra
condition: it waits for the post-commit seam to close before accepting a
terminal result. A commit is durable, and its terminal result readable,
*before* the writer runs the post-commit seam that a crash schedule fires
from. A runner that took the terminal result the moment it appeared could
therefore end a run while the fault armed on its last commit was still
queued. The control actor records the seam against the writer that
opened it, so a writer killed inside its seam releases it by dying, and
every recovered writer must close each new seam it opens. Waiting for the
seam keeps a
commit-indexed fault's chance to fire inside the run rather than in a race
against the observer.

Three wall-clock waits remain in a simulated session, and each is named
where it lives. The first is the provider surface's own settlement
timeout, which only a scripted timeout fault is meant to reach; that is
why a provider request is never parked on the logical clock (see the
fault taxonomy below). The second is `control.attempt`'s budget, which
bounds every call into a tree that may be mid-restart. Its own doc
comment marks it **not simulation-safe**, and "What this does not cover"
below discusses it. The third is the backstop on the runner's retry
pacing, which waits for a restarting root to register its writer. None
of the three is part of a seed.

## The fault taxonomy

| Fault | What it does | What it must not change |
|---|---|---|
| `CrashAtCommit(n)` | Kills the writer after commit `n` is durable and published, before its committer learns of it | anything |
| `CrashDuringEffect(n)` | Kills the writer — and with it, rest-for-one, the strand — while dispatch `n` is running | anything |
| `RefuseCommitStale(n)` | Refuses commit `n` as a stale expectation without applying it, as a concurrent admission would | anything |
| `ReadFault(n)` | Faults the next store read after commit `n` | anything |
| `StealLease(n)` | Fails the writer's next lease renewal after commit `n`, once | anything |
| `DropDoorbell(n)` | Loses doorbell `n` entirely | anything (the checkpoint poll finds the work) |
| `DelayDoorbell(n, ms)` | Delivers doorbell `n` after `ms` of logical time | anything |
| `SlowEffect(n, ms)` | Effect `n` settles only after `ms` of logical time; a provider request is never slowed | anything |
| `ProviderEffectDies(n)` | Provider effect `n`'s process dies without settling | anything |
| `ProviderEffectTimesOut(n)` | Provider effect `n` never settles; the surface's timeout settles it in band | anything |

Three limits on the taxonomy follow from the system's structure rather
than from preference. First, effect loss (the last two rows) is
transparent only where a retry ladder stands behind it, so the schedule
skips it on a deferred poll. pi §3.2 gives every poll error a
response-provenance failure drain, with no retry, so losing a poll is a
semantic change and belongs in a script if it belongs anywhere. Second,
the run's retry ladder is deliberately generous (six attempts against a
backoff the clock skips), so that a schedule cannot turn a completed run
into a failed one by exhausting the attempt count.

Third, a slow effect is transparent only where no real clock is timing
it, so the surface applies `SlowEffect` to tool executions and ignores it
on a provider request. The request runs inside the runtime's provider
deadline (60 ms here) and its two-second cancellation grace, and both are
real time. A park ends only once the runner has advanced the logical
clock through every earlier deadline, one per quiet pass, so how long it
takes in real time depends on the host. Releasing a 2000 ms park took
about 165 ms on an idle machine and four to seven seconds under load. The
loaded case outlived the grace, the attempt settled as
`CancellationUnconfirmed`, and a steer admitted during the park was
folded into the retry, which left seed 14's faulted run one turn short of
its fault-free run (`convergence/ledger`). The park was transparent only
while the runtime called the request before arming its deadline; the
provider custodian moved the call behind the begin permit. Making a slow
provider transparent again would need the runtime's deadline and grace
to read the effects timer seam, which is a runtime change. A live
intervention's rendezvous still runs inside the deadline. The longest
measured under heavy load was 312 ms, so a settlement that misses the
deadline arrives inside the grace and is forwarded unchanged.

Crash faults are capped at one per schedule. Two nested tree kills
exercise nothing that single kills do not, and they multiply run time.

Wire faults are a separate property over the effect plane's framing,
driven by the same generator. Three claims are checked:

- A stream of well-formed frames torn at arbitrary boundaries must decode
  to exactly the frames it was built from.
- A stream with a byte flipped must report a fault or decode to something
  well formed, and a deframer that has faulted must stay faulted.
- A stream cut short mid-frame must deliver the frames that completed and
  carry the rest.

No helper process is involved. Generated bytes are faster and reach cases
a cooperating helper never would.

## The checks

Each check has a name, and a failure reports it.

| Check | Claim |
|---|---|
| `run/terminated` | Both runs reached a terminal result |
| `run/crash-fired` | A commit-indexed crash the faulted run reached actually fired |
| `invariant/boundary` | At every commit boundary, a queued id has its pending register, or its entry, or neither — never both |
| `terminal/registers` | No operation-owned or pending register survives a terminal transaction, and the strand is idle |
| `tree/calls-answered` | Every tool call in the tree has exactly one result entry |
| `terminal/last-result-once` | `strand.last_result` was written once per operation |
| `replay/never-once` | No `replay: Never` call was executed twice |
| `convergence/outcome` | The faulted run's operations ended the same way the fault-free run's did |
| `convergence/projection` | The final projected transcripts match |
| `convergence/ledger` | The usage totals match |
| `effects/no-orphan` | No execution outlives the effect that started it: once the tree is killed, the executor holds no row, the pool has nothing borrowed and every relay is dead |
| `effects/one-settlement` | Every execution a tool started settled exactly once: a caller that stayed heard one settlement and nothing after it, and the executor's books show what it started as completed, failed or lost |

The placement invariant (`invariant/boundary`) is checked *inside* the
commit path, so a violation is reported at the transaction that caused it
rather than at the end of the run. The other checks run once the strand is
idle again.

Two divergences are allowed, and both are encoded in the checks. First, a
`replay: Never` call interrupted in flight comes back as the synthetic
interrupted result for the same tool and call id, so the projection
comparison accepts an error result there. Second, a script that aborts is
a race by design: how far the run got before the abort marker landed is
not a property of the fault schedule. An aborting script is therefore held
to the per-run checks and to nothing about convergence.

Several interventions may share one logical trigger. Queue admissions keep
their script order, and all of them commit before an abort from that same
moment is sent. Without that ordering in the harness, the abort cast raced
the synchronous admission after it, so whether the fault-free script still
had an active run depended on the host scheduler: seed 584 answered
differently on Linux and macOS. The runtime's abort race still exists
after the admission boundary. The rule only gives the comparison oracle
one baseline transcript.

## What the generator reaches

The suite asserts its own coverage. Every run reports the named paths it
reached, and the sweep fails if the union misses any of them. The list
includes the four recovery paths that review finding ORCH-H1 named as
untested:

- `deferred-poll`
- `threshold-compaction` and `overflow-compaction`
- `structural-generated`, with its nested `summary-request`
- `navigation-summarized`

It also includes the two interleavings the same finding said the old
harness structurally could not reach:

- `steer-during-effect`, where the steer commits from inside the live
  assistant effect, so the settlement that follows loses its seq race by
  construction.
- `abort-at-terminal-commit`, where the abort is sent from the writer
  after the terminal transaction is durable and before its committer
  learns of it.

Reaching these paths requires hooks that act. The runtime's default hooks
decline every structural decision and never cross a threshold, which is
why the enumerated harness never reached compaction. The simulation's
hooks trip the threshold from the durable projection (so the decision is
the same after a crash as before it), supply or generate summaries, and
prepare overflow compactions. The runner builds compaction and navigation
acceptance directly with its logical clock and prepared structural inputs,
using the same `machine/acceptance` planner and writer as `api.compact` and
`api.navigate`.

## The effect plane

A simulated tool call is no longer only a scripted result. Before the fault
schedule is consulted, `surface.execute` starts a real execution through
`conformance/simulation/plane`: a broker over the real `broker/executor`
service over a pool of fake helpers (`simulation/fake_jail`, which speaks the
real protocol and holds an execution until it is cancelled). The schedule is
then applied with the execution in flight, and only an effect that survives it
cancels the execution, waits for its one settlement and returns the scripted
result. A `CrashDuringEffect`, a `RestartStrand`, a `SlowEffect` park or an
intervention rendezvous therefore lands while an execution is live, which no
earlier test could stage: the effect process that started it is reaped, and the
relay has to notice its caller is gone, cancel, and settle, and the broker has
to return the helper.

The plane belongs to the runner and not to the tree, so a tree kill leaves it
standing to be inspected. The scripted result never depends on it: the
execution is a witness, and convergence still compares what the script said.
After the tree is killed the runner asks the plane to `verify`
(`effects/no-orphan`, `effects/one-settlement` above), giving the effects a
couple of seconds of real time to unwind. The coverage assertion requires the
sweep to reach `effect-plane-execution` and `fault-during-execution`, and
`simulation_plane_test` shows each check failing on an execution nobody ends.

## Reproducing a failure

A failing seed prints its check, then two annotation lines about how the
run behaved, then the reproduction line:

```
convergence/projection — fault-free [...] but faulted [...]
    [timing] HARNESS LOST A SCRIPTED TURN: faulted run:
      intervening@follow-up-during-effect — ...
    [verdict] NOT REPRODUCIBLE — this seed was run 2 times and failed 1. ...
seed 317  |  script: run(defer>overflow) then navigate | no threshold |
generated/split | abort@turn0  |  faults: crash@c1 + readfault@c3 + dropbell@1
```

The two annotations let a red soak be triaged from its output instead of
by hand. `[timing]` records what the run observed about its own conduct:
whether a real millisecond budget expired, whether any reply went
unobserved, and whether a scripted intervention was claimed and never seen
to land. `[verdict]` is stronger and costs re-runs. The runner replans the
same seed (the same script and schedule, since `plan` draws only from the
seed) and runs it again up to three times. It reports the failure as
`REPRODUCIBLE` only if every re-run failed too.

`NOT REPRODUCIBLE` does not mean nothing is wrong, since a genuine race in
the code under test is unreproducible too. It means this one red run
cannot distinguish a diff from the commit before it. The thing to compare
is the failure *rate* over many runs of the seed. A seed that was stable
before a change and unstable after it is a finding, because becoming
unstable is a behaviour change.

The seed alone re-runs the case. The script and fault summaries make the
shape of the failure legible without a re-run, and they let a failure
that no longer reproduces still be recognized.

The soak entry point corroborates first and shrinks second. On a
reproducible failure it re-runs the case with simpler candidate schedules
(drop one fault, or pull one fault's index toward the start of the run)
and keeps the smallest one that *still fails*. Nothing is inferred: a
reported minimal schedule is one that was observed to fail, so the worst
shrinking can do is fail to shrink. The shrinker has been exercised
against the defect it was built for: with the orphaned-poll fix reverted,
a three-fault schedule reduces to the one fault that still fails. That
check was run by hand against the reverted fix. What the suite pins is
the same reduction over a staged probe, plus the two acceptance rules
below (`simulation_shrink_test`).

A candidate replaces the current case only if it meets two rules, both
enforced in `runner.minimize`, which the session runner and the daemon
runners share:

- **Same check.** It fails the check the original failed, by name. A
  smaller schedule that breaks a different check is another bug. Taking it
  would let shrinking slip from one named check to another and report a
  minimal case for a failure nobody asked about.
- **Corroborated.** It fails that check on its first run and on every one of
  `runner.corroboration_runs` further runs, the same three the original
  failure had to survive. The runs drive real processes, so a racy
  candidate fails by chance, and one run would accept it. The confirming
  runs of a session candidate replan the fault-free baseline, as the
  original's corroboration does; the first run reuses the baseline the
  failing run was judged against.

The cost is asymmetric. A candidate that passes, or fails another check,
costs one run. One that fails the same check costs `1 + corroboration_runs`
runs, plus a fresh fault-free run for each confirming run in the session
runner. The shrink budget (12) counts candidates tried, not runs, so a
shrink that keeps finding reproducible failures spends about four times as
many runs per step as it did before corroboration, and one that finds
nothing costs what it always did. The original corroboration is held to the
same-check rule too: a re-run that fails a different check, like one that
passes, makes the seed unstable rather than reproducible.

Two things are never shrunk:

- An unreproducible failure. Whether a smaller schedule still fails would
  be decided by chance, so a minimal schedule found that way would not be
  a real minimal failing case.
- Scripts. A script's meaning depends on its whole shape, since a turn's
  settlement is chosen by the phase its predecessors produced. Dropping a
  turn produces a different session rather than a simpler one, so a
  "minimal script" found that way would not be a real minimal case either.

That is why the runner does not draw from qcheck or run as a `statem`
spec, although every other randomized test in the tree does
(`docs/gleam-style.md` Part III, "Property and model-based tests"). A
qcheck shrink tree would shrink the script along with the schedule.
`statem` shrinks command lists against a model, but this runner has no
model: its oracle compares a fault-free run with a faulted one. An
accepted shrink must also fail on every one of several runs of real
processes. `statem`'s retries go the other way: they accept a candidate
if any one run fails. The split SplitMix64 seed in
`conformance/simulation/random.gleam` keeps the script fixed while the
schedule changes. The two acceptance rules above are the simulation's own
equivalent of `statem`'s rule that a shrink must keep the same tag.

## Running it

`make check-conformance` runs the fast sweep in about twenty seconds:
forty-eight generated seeds in three chunks, the coverage assertion over
the same seeds, four hundred wire seeds, and the pinned corpus.

Replay one generated session case with `make replay-simulation
SIM_SEED=33`. The target selects only `simulation_test:soak_test`, runs
exactly that seed, and prints the runner's full failure report before
failing. It does not run the fast sweep, the pinned corpus, or unrelated
jailed conformance tests. Repeat the same command to compare verdicts for
the same script and fault schedule; BEAM process interleavings remain
outside the seed's control.

`make soak` runs the long sweep: `SOAK_SEEDS` seeds (default 2000) from
`SOAK_FROM` (default 1), with shrinking. Budget roughly a second per seed.
The soak is enabled through the environment rather than through a
separate target, so `LOOM_SOAK_SEEDS=500 gleam test` inside
`packages/conformance` does the same thing; the target adds the outer
watchdog deadline and the `conformance@simulation_test:soak_test`
selection.

The test framework's per-test timeout is about a minute, and a run that
exceeds it is reported as a timeout rather than as a result. The soak
therefore does not run as one test. `simulation_test:soak_test_` is an
eunit generator that yields one test per chunk of `LOOM_SOAK_CHUNK` seeds
(`SOAK_CHUNK`, default 50), each wrapped in its own deadline of twenty
seconds a seed and titled with its range, for example `soak seeds
1851..1900`. A failing chunk panics with that range in its text, ahead of
the shrunk report and the reproduction line. Chunks run in order within one
invocation; a failing chunk does not stop the ones after it, so the output
may name several ranges. An unset or zero `LOOM_SOAK_SEEDS` yields no
tests.

A soak failure prints the same reproduction line as any other. Re-run
that seed alone with `make replay-simulation SIM_SEED=<seed>`; the failing
check names the property to read. Repeated failures strengthen the
evidence, but they do not establish control over BEAM scheduling. If the
failure does not repeat, an interleaving or another execution condition
outside the seed may be involved (see below). Keep the seed and compare
repeated runs before widening the range.

The pinned corpus keeps past defects under test. A case that found a real
defect is kept as a hand-built script-and-schedule pair rather than as a
seed, because a seed's meaning changes the moment the generator does. A
regression test that silently stops testing its regression is worse than
none.

## The daemon script

A second script runs above the session one, over a real daemon root, a
real registry and a real SQLite catalogue on a temporary state root
(`conformance/simulation/daemon/`). It draws one or two workspaces, one to
three creation keys, and the retries of those keys. Its faults kill the
whole daemon at a named creation step and restart it over the same state
root.

It checks four properties: `creation/one-identity-per-key`,
`creation/no-orphan-file`, `publication/before-execute` and
`replay/equal-catalogue-rows`. Together they require that a creation key
reserves one identity however the kill lands, that a conversation database
never exists without a confirmed catalogue row naming it, and that no
durable record predates its instance's publication.

For every drawn seed, the soak runs three scenarios: creation-key,
lifecycle, and domain retirement. Lifecycle covers restart and
revocation. Domain retirement compares an open after complete domain
cleanup with an open acknowledged while the original cleanup callback is
held. The seed varies which saved session reopens and how many duplicate
opens arrive. Both runs must preserve the accepted operation, avoid
replacement before cleanup release, and converge on the same catalogue
rows and revision after retirement.

The domain hold uses the assembly callback boundary and the real custody
owner. A one-shot claim in the existing simulation control actor selects
the workspace's first retirement; later cleanup proceeds normally. Failure
cleanup disarms a hold not yet reached, or releases the one already
waiting, before stopping the root. No production pause hook or separate
soak loop is added.

The daemon script does not cover kernel enforcement, resource
measurement, or the native TUI drivers, and it cannot. Kernel enforcement
is a claim about what bubblewrap and Seatbelt refuse. Resource measurement
is a magnitude under real load, which a logical clock deliberately does
not spend. The TUI drivers are two real terminal loops over real sockets.
Those stay with `loom-exec --self-test`, `make soak-daemon`, and
`tui_shipped_multiplayer_test`. The two-principal ordering scenario was
dropped rather than deferred: there is one gateway actor per resident
session, and the property it would have checked is already
`gateway_test`'s. The design note's amendments of 2026-09-08 carry the
argument and the kill model in full.

A failing daemon seed is shrunk the way a session seed is: the soak
corroborates first, shrinks only a reproducible failure, and prints a
`[shrunk]` line beneath the `[verdict]` line, under the same two rules
(same check, corroborated). What a candidate is depends on the scenario:

- **Creation key.** `daemon_fault.shrink` offers dropping the kill, moving
  it to an earlier step of the same creation, and moving it to the creation
  before it at the same step. It offers a step only where the generator
  could have drawn it, because an unreachable step parks no builder and the
  run would wait out its real arrival backstop before failing a different
  check. A schedule holds at most one kill, so no candidate can break a
  pairing another fault relied on. If the fault-free run itself fails the
  check, the empty schedule is accepted, and the line says no fault was
  needed.
- **Lifecycle and revocation.** The schedule is one fault drawn from the
  seed, and its coordinates are unordered alternatives: an interrupted open
  against an interrupted stop, a revocation before admission against one
  between admission and delivery. Neither is simpler than the other, and
  treating one as earlier would swap one scenario for another. The only
  candidate is the fault-free run, which answers whether the failure ever
  needed the fault. A failure outside both scripts (the harness failing to
  start a daemon) has no fault to simplify and prints no line.
- **Domain retirement.** The schedule is the held open compared with the
  baseline open. Neither is a simpler form of the other, so the line says it
  was not shrunk.

Scripts are not shrunk in the daemon simulation either.

`make check-conformance` runs a small pinned corpus of daemon seeds.
`make soak-daemon-sim` runs the long sweep, bounded by
`SOAK_DAEMON_BUDGET_SECONDS` (default 120) rather than by a seed count. A
daemon seed's cost depends on the machine's file system and on whether
the schedule drew a kill, so a seed count buys an unpredictable amount of
lane time. The whole budget is spent in one run, which prints how many
seeds it drew and where a reader resuming the range by hand should start.

## The project script

A third script drives one project actor through the pass that asks Jev before the router
(`conformance/simulation/project/`, and
[project-jev-routing.md](../design-notes/project-jev-routing.md)). The actor, its SQLite
ledger and the engine are the real ones. The clock, the fetch, the owner's note, GitHub and
the sessions are the test's. A request waits until the script answers it, and time moves only
when the script says so, so nothing sleeps and a seed takes a few hundredths of a second.

A script is one list of steps. The semantic half is posts, batches of comments, messages that
a relay delivers from a room and sends again when it heard no answer, the relay reading what
there is to post, the router's questions back and its answers, the owner's rulings on both, its decisions, the end of its runs, and a person who stops, closes or retries a ticket or queues
a decided message again. The other half, drawn from its own stream, is what goes wrong: the
service answers late, twice, out of order, with a new model, an unsafe model name, half an
answer, something that is not JSON, a bad status, or not at all; time passes the end of a
pass or of a router's turn; the note becomes unreadable; and the actor dies, between steps or
at a drawn read of its clock, which it reads before every write. It may come back with
another service or no key. Every step means nothing where it does not apply, so any part of a
script is a script, and a failure is shrunk by dropping steps from both halves.

| Checks | What they require |
|---|---|
| `run/`, `restart/`, `ledger/` | The actor starts and goes on, a restart rebuilds the same state, every line reads back and replays, and a seed run again writes the same ledger |
| `request/` | A batch is asked about in at most three passes, and a request goes to the service in force, holds the message it is about, shows no other sender's text, and has the note only for an inferred message |
| `decision/`, `pin/` | A decision by Jev follows its answer and its pin, and names a plain model |
| `inferred/`, `note/`, `owner/` | Inferred work is taken on only when every open inferred ticket was shown, the note declines no possible follow-up, an owner's post is never declined, and an owner's question goes to the router |
| `trigger/`, `fallback/`, `router/` | A trigger is decided once, answered once in each offer, and at the end is decided or with the router; nothing is recorded about one already decided; no router turn ends with a candidate the router was never told of, and the router hears of a trigger's offers in the order they were made |
| `ticket/`, `worker/` | A stopped ticket takes nothing, and a trigger starts one worker |
| `answer/` | An answer into a room goes to a listed sender who addressed the agent, while the owner's table allows it, with its words in the line before |
| `outbox/`, `reply/` | A relay is given each item after its cursor, in order and unchanged, and nothing turns up behind what it has seen; in the end it has stored every reply that was let go once, and the steps of each message can follow each other and end where the engine has it |
| `sender/`, `relay/` | A message arrives once, under its writer's name and class, and as the owner's only when the owner posted it; a relayed one is never lost, and the actor knows a repeat from a new one, across a death too |

`simulation_project_test` runs the pinned scripts and 250 seeds, and fails when a fault or a
decision on its list was reached by neither. `make soak-project-sim SOAK_PROJECT_SEEDS=5000`
runs more, and `make replay-project-sim SIM_SEED=33` runs one. A failure prints its seed and the
shrunk script, which can be pinned as it is printed.

At the end the faults stop, every request is answered and time passes, but the router decides
nothing more. Its turns must run out by themselves, so a turn whose clock was never set again
is found instead of being rescued by a helpful router.

It was built after a review found two faults by reading, and it was judged by whether it
finds faults: twenty-two were put back one at a time and each was caught, by the fast run and
by a seed below 500. The rarest needs a batch decided ahead of its pass, the next batch
delivered, and a death before the first row runs again. Only its pinned script reaches it in
the fast run.

Requeues were added after a fault that the script could not reach: a requeued message's offers
reused receipts that the router's session had already taken, so the router was not told. The
sessions here now take a receipt once, as real ones do. The sweep then found a second fault, an
answer to an ended offer that was applied to the message's new one.

What it leaves out:

- The 45 seconds a pass may take and the 55 of its task run on the machine's own clock, so
  neither runs out here. A pass whose answer never comes stands for both.
- Later comments on a thread that a ticket follows, and the limits on how many triggers wait,
  are not drawn.
- The rule's verdict is written into the ledger and not measured.
- Probabilities are made up to cross the bars. Whether a real model gives good ones is the
  subject of [the comparison](../review/decision-services-2026-12-24.md).

## What this does not cover

**Message interleaving is not controlled.** The runner is deterministic
about *decisions* (which commit is killed, which effects fail, in what
order, what each turn settles with) and reproduces them exactly from a
seed. It does not reproduce the BEAM's scheduling of independent
processes, because it drives real processes rather than a simulated
scheduler. Two runs of one seed can therefore interleave differently, and
both must converge; that is the property being checked. It also means a
failure that depends on a rare interleaving may not reproduce on demand.
A simulator with reproducible interleaving would need the whole runtime to
run on an injected scheduler, which is a larger change than this one.

What *is* controlled is how such a failure reads. Every failure carries
the `[timing]` and `[verdict]` annotations described under "Reproducing a
failure", so an unreproducible failure says so in its own output instead
of looking exactly like a behaviour difference. The costly mistake the
annotations guard against is not tolerating a flake; it is dismissing a
real regression as "the box was busy".

**`control.attempt` still holds a real millisecond budget.** Calls into a
session tree that may be mid-restart run on a disposable process, and
waiting for that process is bounded by real time, not logical time. The
bound cannot be logical: the action blocks on a real OTP call, the logical
clock moves only when the runner moves it, and the runner is the process
doing the waiting, so a logical deadline could never fire. The budget
therefore stays as a **deadlock backstop**: a bound that stops a wedged
call from hanging a CI job, not one anything is expected to reach.

What used to reach the budget routinely was the disposable process
*dying*, the ordinary outcome when the writer it is calling is killed
mid-commit. A process monitor now observes that death and reports it at
once as `Raised`, so it costs no wall-clock time and happens at the same
point in the run on an idle box and a loaded one. The budget expiring is a
separate outcome, `Expired`. Every occurrence is recorded and named in the
run's failure report, so a seed that touched the wall clock says which
call site did it. Neither outcome is treated as proof that the action
failed. An admission whose reply was lost may already be durable, and the
retry paths query the durable state rather than assuming (the same
ambiguity the steer-drop work records).

**A retry waits for the writer to come back.** The runner's admission
ladders count attempts: an operation's acceptance, the subagent's
creation and brief, and the cross-strand send. A request to a writer
that is not registered is refused as unavailable before it is sent, so
an attempt spent while the root is still restarting its writer teaches
the runner nothing. The ladders used to pause one real millisecond
between attempts, which made their real budget a few milliseconds. On a
loaded host, seed 1's crash on the commit before the subagent's creation
left all six creation attempts to meet an unregistered writer, and the
run ended as `run/terminated` with a clean timing line, because an
in-band refusal is not a recorded wait. The pacing now polls until the
root has registered a writer again or has died. A live root must do one
of the two, so the tree bounds the wait; the 3000 ms bound behind it is
a deadlock backstop, and reaching it is recorded as
`expired@writer-restart`.

**A scripted intervention survives both sides of a lost reply.** A live
trigger registers with the control actor and blocks. The runner's own
drive loop, which no simulated fault can reap, takes the decision and
performs the admission. The wait has no separate wall-clock escape,
because it carries the scripted payload rather than a doorbell. Letting
the effect continue while the payload remained queued would permit a steer
or follow-up to land after the settlement it must precede.

The runner's carrier can still lose a synchronous writer call while the
tree restarts. That outcome is ambiguous by itself: the transaction may be
absent, or it may be durable with only its reply lost. The runner resolves
the ambiguity durably:

1. Each simulated intervention carries a deterministic identity in the
   opaque signature of its user-text block.
2. The instrumented store recognizes that identity and appends a reserved
   write-once fact, guarded absent, to the pending-entry transaction.
3. After a carrier dies, the runner reads that fact straight from the raw
   durable session. A present fact settles the intervention as landed; an
   absent fact permits another carrier.

No post-commit observation stands between the durable write and recovery.
Concurrent old and new carriers cannot double-admit, because only one
transaction can satisfy the fact's absent expectation.

The `intervening@path` / `intervened@path` bracket remains. It is no
longer the expected explanation for seeds such as 33 or 53. It now guards
against any future path that spends the in-memory one-shot claim without
making the correlated payload durable. A run that trips it still reports
`HARNESS LOST A SCRIPTED TURN` rather than passing harness damage off as a
convergence finding.

**The `terminal/last-result-once` counter is fenced across commit
visibility** (issue #58). The missing write was in the harness's side
counter, not in the machine's terminal transaction. The memory actor
installed the transaction and replied before `store.commit_and_check`
called `control.note_commit` and bumped `last_result:*`. The runner reads
the unwrapped memory store, so under load it could observe the durable
operation result while the control actor still reported the seam quiet,
accept the terminal, and snapshot the old counter. The same ordering
explains why added logging suppressed the failure and why dedicated
reruns rarely reached it.

The instrumented store now opens a synchronous accounting fence before
calling the inner commit. A successful commit atomically hands that fence
to the post-commit seam, so `seam_quiet` stays false until its counters
and boundary checks are recorded. A failed commit releases the fence
without opening a seam. The writer's existing seam remains responsible for
the scheduled fault that runs after a successful commit.
`simulation_store_test` probes from inside the inner wrapper immediately
after the raw commit becomes visible, where the old ordering
deterministically reported quiet, and checks both the success and error
paths. The fix leaves the production terminal transaction unchanged and
keeps the exact once oracle intact.

**A killed writer releases its fence and its seam** (issue #335). A
`CrashDuringEffect` kills the writer from the effect's process, so the kill
lands wherever the writer happens to be. When it landed between
`commit_started` and `commit_succeeded`, the in-flight count stayed at one
for the rest of the run: `seam_quiet` never turned true, and the runner
waited out its whole idle budget on a terminal result that was already
visible, reporting `run/terminated` with clean timing and an unstable
verdict. A second shape had the same effect: the crash note closed the open
seam, but it is sent before the kill, so the writer could open a new seam
between the two and die inside it. The control actor now keys each fence
and the open seam by the process that opened it, and `seam_quiet` counts
only holders that are still alive. A dead writer's hold is released at the
moment of death rather than by a message that has to race the kill, and a
late message from the dead writer names a pid that no longer counts. The
bookkeeping that writer had not yet done is lost with it, so a commit that
became durable in that window is absent from the commit ordinal and the
side counters. That is the same account a commit-boundary crash has always
given. A terminal commit is not expected in the window, because a strand's
terminal transaction cannot overlap a dispatch of that strand's own effect;
if one ever were, it would surface as `terminal/last-result-once` rather
than as a stall. `simulation_store_test` parks a writer after its inner
commit lands, kills it, and requires the fence to release. It also kills a
writer inside a seam opened after the crash note.

**One backend, one strand, one session.** Every simulated session is an
in-memory store with a synthetic lease. The SQLite backend's own crash
behaviour is the storage conformance suite's subject, and the cold open
test proves a session reopens from a file. Multi-strand interleaving does
not exist yet.

**The effect plane is fake below the executor.** The provider and the hooks
are scripted, and the tools run through the real broker and executor service,
but over fake helpers: no OS process, no jail, no helper binary. The executor's
own lifecycle is therefore exercised under the schedule, and what a helper does
to a payload is not. The jailed end-to-end suite covers that seam, and the wire
property covers the framing between them. The schedule has no fault aimed at a
helper (a crash of one, a stalled cancel); the executor service's own seeded
property test (`broker/test/broker/executor_property_test`) draws those. Two
more limits: a tool's execution lives only from the effect's start to its
scripted end, so the generator does not reach an execution that outlasts the
effect that owns it on purpose (a background job), and the plane's real-time
unwind wait is a backstop of the same kind as `control.attempt`'s, not part of
a seed.

**Scripts are shallow in one direction.** A generated script has one run
operation followed by at most one standalone compaction or navigation, at
most one deferred turn, and at most three assistant turns. Widening the
generator reaches longer sessions, at a cost in run time, not correctness.

**The clock is not adversarial.** Time moves forward, one deadline at a
time. Clock skew between components is impossible here by construction
rather than tested, and a clock that jumps backwards is not simulated.

## Where the code lives

| Path | What it holds |
|---|---|
| `conformance/simulation/random.gleam` | The splittable SplitMix64 generator every choice is drawn from |
| `conformance/simulation/vclock.gleam` | The logical clock and its timer wheel |
| `conformance/simulation/script.gleam` | The operation DSL and its generator |
| `conformance/simulation/fault.gleam` | The fault taxonomy, schedule generation, and shrink candidates |
| `conformance/simulation/control.gleam` | The counters, one-shot claims, and runtime handle that outlive the tree |
| `conformance/simulation/store.gleam` | The instrumented session: commit counting, stale refusals, read faults, the stealable lease |
| `conformance/simulation/surface.gleam` | The scripted provider, tools, and hooks; the tools open an execution through the plane |
| `conformance/simulation/plane.gleam` | The effect plane: a broker over the executor over fake helpers, and the two `effects/` checks |
| `conformance/simulation/fake_jail.gleam` | The fake helper the plane's pool runs |
| `conformance/simulation/invariant.gleam` | The named per-run checks |
| `conformance/simulation/runner.gleam` | Seed to verdict: execute, compare, report, and `minimize`, the shrink search every runner shares |
| `conformance/simulation/wire.gleam` | The framing properties |
| `conformance/simulation/project/` | The project script, its service and world, its checks and its runner |
| `conformance/test/conformance/simulation_project_test.gleam` | The project simulation's pinned scripts, fast sweep, coverage assertion and soak gate |
| `conformance/test/conformance/simulation_shrink_test.gleam` | The two acceptance rules over staged probes, and the daemon shrink candidates |
| `conformance/test/conformance/simulation_test.gleam` | The fast sweep, the coverage assertion, the pinned corpus, the soak gate |

Each path is relative to its package's source root. The plane these tests
exercise is described in `docs/architecture/orchestration.md`;
`docs/review/orchestration.md` finding H1 is what they were built to
close.
