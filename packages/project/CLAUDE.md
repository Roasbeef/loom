# project

## Purpose

The engine of project mode ([design note](../../docs/design-notes/project-mode.md),
[protocol-change/106](../../protocol-change/106-project-mode.md)): a pure,
replayable state machine that turns outside events into units of authorized
work. `engine.apply(state, event)` returns the next state and a list of
effects, or a refusal that leaves the state untouched. `engine.replay` folds a
list of events into a state, so the ledger stores events and nothing else.
An actor in `client` (`client/daemon/project_host`) holds the state, persists each accepted
event before acting, performs the effects, and feeds their outcomes back as
events. The package performs no I/O and reads no clock; times are system
milliseconds that the caller passes in.

Portable by rule. No `@external`, no `gleam_erlang`/`gleam_otp`, no Loom
package, no `panic` or `let assert` in `src`: lint R6 holds it to the same
subset as `core`, `machine`, `prompt`, `gepa` and the others in
`lint/policy.portable_packages`. Two properties rest on that: the state space
is explored by a model-based test over random event sequences with no
processes, and the ledger codec reads the same events on either target. The
suite runs on both, and `scripts/check.sh` runs it on JavaScript through
`scripts/portable_js_test.sh`. The dependencies beyond the standard library
are `gleam_json`, `evalstat` and `jevelin`, all of which have both targets. `jevelin`
is the sans-I/O Jev library and is a path dependency (`../../../jevelin`) until
it is pinned for release.

## Modules, in reading order

- `project/model` is the vocabulary: identifiers, `Trigger` with its gate
  `Inputs`, `Mandate` and `Scope`, `Report`, `Head`, `Routing`, `RouteKind`
  and `Relation`, the demand and outcome words, and the derived names
  `ticket_for`, `request_key` and `branch_name`. `TicketTitle` is opaque and
  capped.
- `project/gate` decides strength and acceptance. `classify` is the authority
  table plus the generation limit (`max_generation`); `acceptance` says
  whether an inferred trigger may be accepted (`Auto`, a rule and a current
  verdict), recorded only (`Observe`) or refused.
- `project/asking` also says what is only overheard (`overheard`: settled as ignored if
  the router says nothing) and what a note of another's words may rest on (`heard_from`).
- `project/asking` decides whom the router may answer besides the owner, how often and
  when, and by `company` and `may_begin` whether a run may begin something nobody asked for.
  It reads the thread and the offered batch and keeps no state.
- `project/host` holds `CheckPassed`, an opaque proof whose only constructor,
  `host.passed`, belongs to the host's event path and to the codec.
- `project/readiness` owns `Readiness` and its transition table. `Ready`
  needs a `CheckPassed`; a person's publish is a separate state.
- `project/protect` is the protected-path matcher: a literal path or a
  trailing `/**`, compared without case, plus `with_check`, which adds the
  words of the check command. The host feeds it the diff's paths.
- `project/overlap` decides which open tickets' commits the host compares and
  when (`Watch`, `next`, `settled`), pairs the ones that change the same files
  (`pairs`) and drops a finding whose commits moved on (`visible`). It is not
  an event and not in the ledger (protocol-change/140): the host runs Git and
  the board shows the answer.
- `project/stage` is the pure stage function with the wire spelling,
  including `ended/<outcome>`.
- `project/policy` maps a `Mandate` to a `WorkerPolicy` of plain data, taking
  nothing else by type (`for_mandate`; `derive` is a reserved word in Gleam).
- `project/event` has `Event`, `Effect` and `Refusal`.
- `project/state` has `State`, `Ticket`, `Assignment`, the stored trigger
  records and the pure queries every transition shares.
- `project/engine` dispatches events and owns modes, verdicts, the policy
  version and the token ceiling. It calls `project/intake` (a trigger arrives,
  is gated and recorded on its thread, then delivered to subscribers or
  queued), `project/queue` (the bounded per-source candidate queue and the
  router's batches), `project/route` (the router's decisions),
  `project/direct` (what the router does in words of its own: a note that opens
  a ticket on an owner's post, writes to a worker, or neither, for a rename and
  a close, protocol-change/145),
  `project/news` (which tickets came to rest since the router was told, when a wake
  may go out, and the router's own messages to the owner, protocol-change/146),
  `project/schedule` (worker slots) and `project/work` (a ticket from
  assignment to conclusion).
- `project/jev` is the pure half of routing a trigger with Jev
  ([design note](../../docs/design-notes/project-jev-routing.md)): `listing`
  picks the tickets a request offers, `request` builds the questions and the
  state object with jevelin, `accept` validates the reported model name,
  `decide` combines the answers into a `Decision` under fixed bars and one
  configured bar, and `still_offered` names the candidates the model router
  still receives. A listed ticket carries text only where it may: an explicit
  one its title and the start of its opening message, an inferred one its
  sender's own first line and only in a request about that sender. It sends
  nothing, holds no key and has no authority: a
  decision names a ticket the request listed, or new work, or a decline, or a
  fallback, and `route.route` still checks it. `jev.Why` is routing's reason in
  the ledger's words: `Unavailable`, `Invalid` and `NoKey` are the shared
  client's `client/jev.Failure` converted by `client/project_jev_judge.why_of`,
  so this package names no transport.
- `project/jev_verdict` is what a live verdict over Jev reads from its trials:
  `health` counts how they ended (decided, abstained, failed), `sweep`
  redecides the recorded answers at each attach bar for coverage and agreement,
  and `silver` compares Jev with the router's record. It reports and gates
  nothing. `judge.judge` gates the composed decider.
- `Judgement` (in `project/model`) is what Jev answered for a trigger, in basis
  points. `Routed` and `RoutedIgnore` carry it as an optional field, the engine
  keeps it on the stored trigger, and `AgentChosen` records the catalogue agent
  for an offered trigger under its own event tag, so an older build refuses it.
  `jev.declined_for` reads a decline's reason back from it. A ticket's agent is
  its origin trigger's (`state.agent_of`). No rule reads
  either.
- `project/codec` is the ledger's JSON form of an event, with total decoders.
- `project/snapshot` is the engine's whole state as one JSON document, with total
  decoders, and `retire`, the retention rule: it drops tickets that ended and
  triggers that were settled before a horizon and that nothing remaining names, and
  says what became of each trigger it dropped. `decode(config, encode(s)) == Ok(s)`
  is a property the model-based test checks on every state it reaches. A labelled
  trigger is never retired.
- `project/tape` records the triggers of one source and rule from the state:
  each with the thread as it stood at that trigger (the thread's entries from the
  trigger's own back, so a later comment cannot enter), the relation the gate
  saw, and what the router answered. A pure value with a total decoder.
- `project/judge` turns labelled frames into `evalstat` rows (a trigger is a task,
  a trial passes when the decision matches the label) and asks the instrument for
  a verdict. `replay_samples` runs a gate function with the router's recorded
  answers served back; `live_samples` takes a decision callback, and
  `labelled_frames` gives a host that decides in parallel its work. `outcome_of`
  passes a finding only when it is not `Harmed`, the instrument's interval stays
  above a thirty-point drop (`max_bound_points`), and the candidate's own agreement
  with the labels reaches `min_agreement_points` (75) in each label class, which
  `Finding.agreement_points` carries as the lower of the two. `check_labels` refuses
  fewer than thirty labels, and a set with no accept or no reject. It adds no statistic.
- `project/standing` words where a pair stands (`none`, `failing`, `stale`,
  `current`), what a pass claims, why a verdict failed (`failure`), and the
  refusal of `auto`, for every surface.

## Invariants that break things when violated

- **A verdict is current only under the exact pin in force.** `state.verdict_of`
  compares the verdict's `Pin` (policy version, router prompt revision, router
  model) with `state.pin_of`; `PolicyVersionSet` and `RouterPinSet` demote every
  `Auto` pair left without a current passing verdict, in the event itself, so the
  demotion is in the ledger. `RouterPinSet` with the values already held changes
  nothing.
- **Labels count toward the rule the trigger matched.** `Labelled` is refused
  (`NotLabellable`) for a trigger the state does not hold or no rule matched. The
  owner-only check is the host's; the event carries the principal.
- **A tape holds the thread as it stood.** `tape.record` cuts a thread at the
  trigger's own entry. Never read a thread's later entries into a frame.

- **`Ready` needs the host's proof.** `readiness.check_passed` is the only way
  into `Ready` and takes a `host.CheckPassed`; a worker `Report` has no
  `Ready`. A later commit (`readiness.new_commit`) invalidates a pass. A
  publish past a failing check is `PersonPublished`, which lands in
  `Published`, not `Ready`.
- **Strength is set once, by the gate.** `intake` stores the gate's verdict;
  `work.open` builds the mandate from it. No routing event carries a
  strength. Accepting, attaching or resuming with an inferred trigger needs
  `gate.Proceed`; `Observe` records `WouldAccept` and changes nothing else.
- **Only admitted triggers travel.** A non-admitted trigger is recorded on
  its thread and has no `Deliver` or `OfferCandidates` effect.
- **Inferred text never steers an explicit ticket.** `intake.takes` gives an
  inferred trigger only to a ticket whose own mandate is inferred, `route`
  refuses `Attach` and `Resume` of one onto an explicit ticket
  (`InferredOntoExplicit`), and `work.retry` leaves inferred entries out of an
  explicit ticket's rebuilt inbox. `accept` still opens an inferred ticket.
- **A person's stop is final.** `work.withdraw` ends the ticket as
  `StoppedByPerson`, clears its demand and inbox, and every other transition
  refuses a withdrawn ticket. Stop is reachable only from `PersonStopped` or
  from an offered trigger the gate admitted as explicit.
- **Overload sheds from the inferred end.** `queue` sheds inferred triggers
  first and records each as `Shed`; an explicit trigger is never dropped and
  queues past the bound when nothing inferred is left to shed. A source
  stops inferring while its open tickets that need a person exceed
  `attention_limit`, and the token ceiling holds inferred work.
- **An actor's rate is capped.** `queue.actor_cap` (20) inferred triggers from one
  actor of a source within an hour reach the router; the next is `Decided(Shed)`.
  Held triggers do not count. Explicit triggers have no cap.
- **A pull request is a thread the ticket follows.** `PullRequestOpened` subscribes
  the ticket to `model.pull_request_thread` of the URL (`gh-<n>`), so a comment on
  the pull request reaches the worker that wrote it, and a source can count a
  failure on it as one more hop (`Trigger.generation`).
- **Retention keeps what can still be named.** `snapshot.retire` never drops an open
  ticket, a trigger that is queued, offered, awaiting or unrouted, or one a
  remaining ticket names. A dropped trigger's id is unknown to later events, which
  refuse it as `UnknownTrigger`.
- **Batches are recomputed on replay, so a change to them is an event.** The
  ledger holds what was routed and not what was offered. `OwnerPostsApart` is the
  line from which an owner's posts go out in a batch of their own, ahead of the
  rest (`State.offering`, statem tag `apart`); lines before it replay under the
  old batches. The host commits it once, at boot. Never change `queue.batch`
  without such an event: a routing recorded from the old batch would be refused
  as `NotOffered` and the project would not start.
- **News is a list of ids, kept by comparing.** `engine.apply` runs `news.follow` after
  every accepted event: a ticket whose stage or question changed and that now rests is
  `waiting`, one that went back to work is dropped, and what a person or the router did
  is never news. `State.news` is `None` until `RouterHears`, which the host writes once,
  so an older ledger replays without any. `RouterTold` takes the router's turn as a
  batch does (`RouterBusy`, `news.telling`), and is refused when `news.due` would not
  send it: a minute apart, twenty an hour, six for one ticket until a person speaks, none
  at the token ceiling. `RouterSaid` is bounded at twelve an hour, and its question
  stands until the owner's next post. The statem tag is `news`.
- **An answer opens nothing.** `RoutedAnswer` settles an offered trigger as
  `state.Answered` and has no effects (statem tag `answer`). It takes an owner's post, or
  a message whose source marked it `AnswersAllowed`, from a listed sender who addressed
  the agent (`asking.invited`, protocol-change/158). `Requeued` takes it back when work
  was wanted. The answer's text is a host record.
- **Agents that answer each other come to rest.** A thread takes `asking.max_unattended`
  answers to `ListedBot` messages that came since a person's last one (statem tag
  `answer-loop`, reached by the `talk` script). The next is `Held(HeldByAnswers)`, or
  refused as `AnsweredEnough` when it is already offered.
- **A settled message is answered again only on the owner's word**, which is a post of
  theirs in the offered batch (`asking.owner_has_the_floor`). One that became work is
  answered only in a turn about its ticket: `news.askers` names the newest of each thread,
  and `news.report` takes one answer each and changes neither message nor ticket
  (protocol-change/171, statem tag `report`, reached by the `ask_for_work` script).
- **Slots.** `max_workers` general slots plus one reserved for a ticket whose
  demand is `ByPerson`. `schedule.run` is the only place an assignment is
  made, and it skips withdrawn and ended tickets.
- **A slot is held only while the session works.** When a ticket's work waits
  for a person (`AwaitingReview`, `Ready` or `Published`) and its worker's
  latest report is an idle `Waiting` with no question, no person's message
  since and a head already read, `work.rest` ends the assignment as
  `SessionRested`: the slot is free, no `StopSession` is owed, and the session
  and clone stay. The next assignment of the ticket is seated in the same
  session by the host. A report with no head leaves resting to
  `HeadObserved`, because a worker told to look again may have committed. A
  new assignment clears the ticket's latest report, so a worker that has just
  started is never taken for the idle one before it. Ending the ticket
  (`withdraw`, `end_ticket`) turns a rested assignment into an exited one and
  stops the newest one's session. The statem tag is `rest`.
- **A failed check is seen, and no open ticket is stuck.** `work.check_finished`
  keeps a `model.Rejection` on the ticket (commit, digest, `cause`, `handling`)
  and counts `failed_heads`, the different heads in a row that failed. The worker
  is `WorkerTold` only for a `TestFailure` with a live assignment and at most
  `work.max_failing_heads` (3) heads; an `EnvironmentFailure` and the fourth head are
  `PersonNeeded`. A worker's next report ends `WorkerTold`. `state.check_fact` feeds
  `stage` row 6, `person/check`: a failure at the head, readiness `InProgress`, and
  nobody handling it. The same commit seen again is not checked again; a person
  re-runs it with `RecheckRequested` (`work.recheck`, listed as `action.Recheck`
  through `state.recheckable`), which clears the rejection while the check runs
  so the action is not offered twice. A person's answer, a pass and a re-run reset
  `failed_heads`. A session that a person has just answered reads `working`, not
  `idle`. The statem tag `stuck` says that no open ticket reads `idle` without the
  host owing it a head reading, a verdict or a publish; the one exemption is an
  assignment ended as exited or crashed with nothing owed, which the host never
  sends (`machine_test.check_next_step` says so).
- **A worker that never reported is failed, not idle.** The host's
  `WorkerFailed` ends the assignment as crashed, sets the latest report to
  `Failed` and keeps the host's reason in `Ticket.failure`; a new assignment
  or a report clears it.
- **`project/action` is the one list of what a person may do.** An action is
  listed exactly when its event is accepted and changes the ticket (statem tag
  `actions`), the wire carries the list, and no client derives it.
- **Check rule.** `work.check_rule` requests a check only for a `Waiting`
  report with no question and a head that differs from `last_checked`; a diff
  touching protected paths goes to `AwaitingReview` and requests none. A
  report with no head asks the host to read one (`ObserveHead`), and the
  host's `HeadObserved` runs the same rule; it is refused as `Stale` once the
  worker has moved on. A new head clears the pass, the `review` reason and the
  recorded rejection.
- **The host asks a person by `ReviewRequested`**, naming the commit it was
  about (stale once the head moves). A ticket still in progress goes to
  `AwaitingReview`; a ready or published one keeps what it earned and shows
  `review`.
- **Answers travel as deliveries.** `Answered` delivers `model.answer_id` to the
  live assignment, or queues it in the ticket's inbox for the next one. There is
  no separate relay effect.
- **The router's offers are bounded.** `queue.max_offers` (3): a candidate
  still unrouted when its third turn ends becomes `Decided(Unrouted)`, explicit
  or not, and `Requeued` starts its count again. `State.offers` is the count.
  The host ends a router turn from the router session's run-end hook
  (`project_host.router_run_ended`, stamped with the run's end time and
  ignored if it predates the batch's delivery), with the turn deadline as the
  fallback. Each offer is delivered under its own receipt, so a re-offer wakes
  the router.
- **Session ids are not derived.** The catalogue mints them. An assignment
  carries `model.request_key(project, ticket, seq)` for idempotent creation,
  and `SessionBound` records the id once the host has one.
- **A new event is one constructor, one `to_json` arm, one decoder arm.**
  `to_json` is exhaustive. Enumerations share one table per type in the codec.

## Tests

`test/project/engine_test.gleam` drives one rule per test.
`test/project/machine_test.gleam` is the `statem` check: random sequences over
the engine, with each invariant above checked after every accepted event
against a shadow of the log, and a replay check at the end of each run. Its
second test asserts the generator reaches the guarded states. Fixed seeds
throughout. `test/project/tables_test.gleam` covers the gate, stage, policy,
readiness and names; `test/project/codec_test.gleam` the codec properties.
`test/project/verdict_test.gleam` is slice 6: tapes, labels, the computation
(an A/A property and planted drops on fixed seeds), the pin and the `auto` gate
across a restart.

## Dependencies

`gleam_stdlib`, `gleam_json` and `evalstat`; `gleeunit`, `qcheck` and `statem`
for tests.
`client` and `tools` depend on it (types and the codec); the engine's actor is
`client/daemon/project_host`.
