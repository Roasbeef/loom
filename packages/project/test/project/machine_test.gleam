//// A model-based test of the whole engine: random event sequences, with the
//// design's invariants checked after every accepted event.
////
//// The engine is the only thing that can say what a state is, so the model
//// is the engine's own state, advanced by `apply`. What makes the check more
//// than a tautology is the shadow the system under test keeps beside it: a
//// log of accepted events, the commits for which the host's check passed,
//// the tickets a person stopped and the tickets a person's message reached.
//// Each invariant is stated against that shadow or against the effects a step
//// returned, never against a second copy of the engine's own logic.
////
//// ## The invariants, by tag
////
//// - `ready`: a ticket is `Ready` only at a commit the host's check passed
////   for, and only while that commit is its head.
//// - `deliver`: no effect delivers or offers a trigger the gate did not
////   admit, and every offered trigger is marked offered.
//// - `stopped`: a stopped ticket's mandate stays withdrawn, its demand is
////   cleared and it never gets another assignment.
//// - `shed`: no explicit trigger is ever shed.
//// - `slots`: live assignments never exceed `max_workers` plus one, general
////   ones never exceed `max_workers`, reserved ones never exceed one.
//// - `reserved`: only a ticket a person's message reached holds the reserved
////   slot.
//// - `offer`: a batch holds at most twenty candidates, explicit first.
//// - `apart`: once the ledger sets the owner's posts apart, a batch holds only
////   them or none of them, and none of them only when none was waiting.
//// - `answer`: only an offered post of the owner's is answered, it is settled
////   by it, and an answer opens no ticket and has no effect.
//// - `check`: a check is requested exactly when a worker reports `Waiting`
////   with no question and an unchecked head free of protected paths.
//// - `inferred`: inferred work is accepted, attached or resumed only when
////   the gate says `Proceed`.
//// - `steer`: no `Deliver` effect and no inbox entry on a ticket with an
////   explicit Mandate names a trigger the gate admitted as inferred.
//// - `stop`: the router stops a ticket only on an explicit trigger.
//// - `queue`: only admitted triggers are queued, and a trigger is never both
////   queued and offered.
//// - `protected`: a ticket is never `Ready` at a commit whose diff touches a
////   protected path, however the check events are ordered.
//// - `unrouted`: a candidate is offered at most `queue.max_offers` times, and
////   one left unrouted had spent all of them.
//// - `limbo`: a trigger waiting for the router is in the queue and one the
////   router holds is on its table, so no candidate, explicit or inferred,
////   falls out of both.
//// - `news`: the router is woken only when it has nothing in front of it, for
////   tickets at rest, within the limits on wakes, and it writes to the owner
////   within the limit on messages.
//// - `rest`: a ticket whose work waits for a person while its worker is idle
////   holds no slot, unless the host has yet to read the worker's head.
//// - `ended`: a ticket that ended holds no slot, however it ended.
//// - `working`: a ticket in review, ready or published whose running
////   assignment's worker has reported nothing or only progress, or has been
////   spoken to since its last report, reads `working`, not `person/review`.
//// - `actions`: the actions a ticket lists are exactly those whose event the
////   engine accepts and acts on.
//// - `stranded`: only a busy router holds candidates, so a turn that ends
////   releases every one of them, to the queue or to a person.
//// - `replay`: replaying the accepted events rebuilds the final state.
//// - `snapshot`: the final state reads back from its snapshot, as the state
////   that retention keeps, which never drops an open ticket or an unsettled
////   trigger (`retire`).
////
//// A command names no identity by value that it could not find again: tickets
//// and offered triggers are drawn from the model, so deleting a command while
//// shrinking leaves later ones meaningful. The seed is a constant.

import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import project/action
import project/engine
import project/event.{type Effect, type Event}
import project/gate
import project/host
import project/model.{
  type CommitId, type TicketId, type TriggerId, CommitId, Head, TriggerId,
}
import project/news
import project/queue
import project/readiness
import project/snapshot
import project/stage
import project/state.{type State}
import qcheck.{type Generator}
import statem
import support/gen
import support/world

// --- the system under test and its shadow ------------------------------------------

fn project_config() -> state.Config {
  state.Config(..world.config(), queue_limit: 2)
}

fn project_state() -> State {
  state.start(project_config())
}

type Sut {
  Sut(
    state: State,
    log: List(Event),
    passed: Dict(TicketId, List(CommitId)),
    stopped: List(TicketId),
    reached: List(TicketId),
    awaiting_head: List(TicketId),
  )
}

fn fresh_sut() -> Sut {
  Sut(project_state(), [], dict.new(), [], [], [])
}

fn violation(tag: String, detail: String) -> statem.Violation {
  statem.Violation(tag:, detail:)
}

// Hold an invariant or fail with its tag.
fn holds(
  ok ok: Bool,
  tag tag: String,
  detail detail: String,
) -> Result(Nil, statem.Violation) {
  case ok {
    True -> Ok(Nil)
    False -> Error(violation(tag, detail))
  }
}

// --- generators --------------------------------------------------------------------

fn pool(prefix: String, size: Int) -> Generator(String) {
  qcheck.map(qcheck.bounded_int(0, size - 1), fn(n) {
    prefix <> int.to_string(n)
  })
}

// Zero up to, not including, `size`.
fn counted(size: Int) -> List(Int) {
  list.index_map(list.repeat(Nil, size), fn(_, position) { position })
}

// Offered triggers when there are any, doubled in weight, else the pool.
fn trigger_ids(current: State) -> Generator(TriggerId) {
  let pooled =
    list.map(counted(10), fn(n) { TriggerId("k" <> int.to_string(n)) })
  gen.one_of(list.flatten([current.offered, current.offered, pooled]))
}

// Existing tickets when there are any, with an occasional unknown id so
// refusals stay covered.
fn ticket_ids(current: State) -> Generator(TicketId) {
  let derived =
    list.map(counted(10), fn(n) {
      model.ticket_for(TriggerId("k" <> int.to_string(n)))
    })
  case current.order {
    [] -> gen.one_of(derived)
    [_, ..] ->
      gen.one_of(
        list.flatten([current.order, current.order, current.order, derived]),
      )
  }
}

fn arrival() -> Generator(Event) {
  qcheck.map6(
    pool("k", 14),
    pool("th", 4),
    gen.one_of(["me", "pat", "eve", "loom-bot"]),
    qcheck.tuple2(gen.sender(), gen.addressing()),
    qcheck.tuple2(
      gen.one_of([None, world.matched(), world.matched()]),
      qcheck.bounded_int(0, 4),
    ),
    gen.one_of(["github", "slack", "room", "aside"]),
    fn(id, thread, actor, who, rule, source) {
      // Some of what the owner says is a post, which starts its own thread. The
      // rest is typed into a ticket's.
      let thread = case who.0 == model.Owner && rule.1 < 2 {
        True -> id
        False -> thread
      }

      // One source lets the router answer, and two have what is only overheard
      // read, one of them with answers. Each marks a stranger's message and one of
      // the wrong addressing as well, which must change nothing.
      let answers = case source {
        "slack" -> model.AnswersAllowed
        "room" -> model.OverheardMayAnswer
        "aside" -> model.Overheard
        _ -> model.AnswersWithheld
      }

      event.TriggerArrived(
        model.Trigger(
          id: TriggerId(id),
          source: model.SourceId(source),
          thread: model.ThreadId(thread),
          actor: model.ActorId(actor),
          inputs: model.Inputs(who.0, who.1, rule.0, answers),
          generation: rule.1,
          at_ms: 1,
        ),
        world.bot,
      )
    },
  )
}

fn routed(current: State) -> Generator(Event) {
  qcheck.bind(trigger_ids(current), fn(trigger) {
    qcheck.bind(ticket_ids(current), fn(ticket) {
      // Jev's judgement rides on a routing about a third of the time, so a
      // sequence mixes judged and unjudged settlements of the same trigger.
      qcheck.bind(judged(), fn(judgement) {
        qcheck.from_weighted_generators(
          #(
            8,
            qcheck.return(route(
              trigger,
              model.Accept(model.title("t")),
              judgement,
            )),
          ),
          [
            #(6, qcheck.return(route(trigger, model.Attach(ticket), judgement))),
            #(2, qcheck.return(route(trigger, model.Resume(ticket), judgement))),
            #(3, qcheck.return(event.RoutedStop(trigger, ticket))),
            #(2, qcheck.return(event.RoutedIgnore(trigger, judgement))),
            #(1, qcheck.return(event.RoutedAnswer(trigger))),
            #(
              1,
              qcheck.map(note(), fn(note) {
                event.RouterOpened(trigger, note, model.title("part"), None)
              }),
            ),
            #(
              2,
              qcheck.map2(
                note(),
                gen.one_of([None, Some(trigger)]),
                fn(n, post) { event.RouterWrote(ticket, n, post) },
              ),
            ),
            #(1, qcheck.return(event.RouterRenamed(ticket, model.title("new")))),
            #(1, qcheck.return(event.RouterClosed(ticket))),
            #(
              2,
              qcheck.map(gen.ident("agent"), fn(agent) {
                event.AgentChosen(trigger, agent)
              }),
            ),
          ],
        )
      })
    })
  })
}

// Few enough ids that a note is often written twice.
fn note() -> Generator(event.Note) {
  qcheck.map(pool("n", 14), fn(id) { event.Note(TriggerId(id), 1) })
}

fn judged() -> Generator(Option(model.Judgement)) {
  qcheck.from_weighted_generators(#(2, qcheck.return(None)), [
    #(1, qcheck.map(gen.judgement(), Some)),
  ])
}

fn route(
  trigger: TriggerId,
  kind: model.RouteKind,
  judgement: Option(model.Judgement),
) -> Event {
  event.Routed(model.Routing(trigger, kind, [], [], None, None), judgement)
}

// The rule that starts the news, until it is in force, and then a wake for what
// waits. The time moves on from the last wake, sometimes by too little.
fn wakes(current: State) -> Generator(Event) {
  case current.news {
    None -> qcheck.return(event.RouterHears)
    Some(news) -> {
      let last = list.first(news.told_ms) |> result.unwrap(0)
      let tickets = case news.waiting {
        [] -> qcheck.map(ticket_ids(current), fn(id) { [id] })
        waiting -> qcheck.return(waiting)
      }
      qcheck.map2(gen.one_of([1000, 60_000, 70_000]), tickets, fn(later, ids) {
        event.RouterTold(last + later, ids)
      })
    }
  }
}

fn says(current: State) -> Generator(Event) {
  let last =
    option.map(current.news, fn(news) { news.said_ms })
    |> option.unwrap([])
    |> list.first
    |> result.unwrap(0)
  qcheck.map2(pool("s", 9), gen.one_of([event.Tells, event.Asks]), fn(id, asks) {
    event.RouterSaid(event.Note(TriggerId(id), last + 1000), asks)
  })
}

// Project-level controls, leaning towards getting a pair into `Auto` so that
// inferred work is reached: a pair without a current verdict is first given
// one, then switched on. Everything else stays possible.
fn project_controls(current: State) -> Generator(Event) {
  qcheck.bind(
    gen.one_of([model.SourceId("github"), model.SourceId("slack")]),
    fn(source) {
      let ready =
        state.verdict_of(current, source, world.rule) == gate.VerdictCurrent
      let lean = case ready {
        True -> event.ModeSet(source, world.rule, model.Auto)
        False -> world.verdict(source, world.rule, "v1", model.VerdictPassed)
      }
      qcheck.from_weighted_generators(#(8, qcheck.return(lean)), [
        #(
          2,
          qcheck.map(
            gen.one_of([model.Off, model.Observe, model.Auto, model.Limited]),
            fn(mode) { event.ModeSet(source, world.rule, mode) },
          ),
        ),
        #(
          1,
          qcheck.map2(
            gen.one_of(["v1", "v2"]),
            gen.one_of([model.VerdictPassed, model.VerdictFailed]),
            fn(version, outcome) {
              world.verdict(source, world.rule, version, outcome)
            },
          ),
        ),
        #(1, qcheck.map(gen.one_of(["v1", "v2"]), event.PolicyVersionSet)),
        #(
          1,
          qcheck.map(
            gen.one_of([model.CeilingClear, model.CeilingReached]),
            event.CeilingChanged,
          ),
        ),
      ])
    },
  )
}

// Events about one ticket, with the commit chosen from what the ticket holds
// so that checks and publications have a chance to match.
fn ticket_events(current: State) -> Generator(Event) {
  qcheck.bind(ticket_ids(current), fn(ticket) {
    let held = case dict.get(current.tickets, ticket) {
      Ok(found) -> option.or(found.last_checked, found.head)
      Error(Nil) -> None
    }
    let commit = case held {
      Some(commit) -> qcheck.return(commit)
      None -> qcheck.map(pool("c", 3), CommitId)
    }
    let known = case dict.get(current.tickets, ticket) {
      Ok(found) -> list.length(found.assignments)
      Error(Nil) -> 0
    }
    let seq = qcheck.bounded_int(1, int.max(1, known))
    let by = qcheck.return(model.PrincipalId("owner"))
    qcheck.from_weighted_generators(#(10, reported(ticket, seq)), [
      #(6, observed(ticket, seq)),
      #(2, reviews(ticket, commit)),
      #(5, qcheck.map(seq, event.AssignmentLive(ticket, _))),
      #(
        4,
        qcheck.map2(
          seq,
          gen.one_of([model.SessionExited, model.SessionCrashed]),
          fn(s, end) { event.AssignmentEnded(ticket, s, end) },
        ),
      ),
      #(
        1,
        qcheck.map(seq, fn(s) {
          event.SessionBound(
            ticket,
            s,
            model.SessionId("s" <> int.to_string(s)),
          )
        }),
      ),
      #(
        2,
        qcheck.map2(qcheck.bounded_int(1, 2), by, fn(q, who) {
          event.Answered(ticket, q, who)
        }),
      ),
      #(
        1,
        qcheck.map(pool("k", 10), fn(t) {
          event.InputFailed(ticket, TriggerId(t))
        }),
      ),
      #(
        1,
        qcheck.map(pool("k", 10), fn(t) {
          event.InputDelivered(ticket, TriggerId(t))
        }),
      ),
      #(5, qcheck.map2(commit, passes(), fn(c, ok) { check(ticket, c, ok) })),
      #(
        2,
        qcheck.map2(commit, by, fn(c, who) {
          event.PersonPublished(ticket, who, c)
        }),
      ),
      #(6, qcheck.map(note(), event.RouterWrote(ticket, _, None))),
      #(3, qcheck.map(by, event.PersonStopped(ticket, _))),
      #(2, qcheck.map(by, event.PersonClosed(ticket, _))),
      #(
        2,
        qcheck.map(seq, fn(s) { event.WorkerFailed(ticket, s, "no session") }),
      ),
      #(2, qcheck.map(by, event.RetryRequested(ticket, _))),
      #(3, qcheck.map(by, event.RecheckRequested(ticket, _))),
      #(
        2,
        qcheck.return(event.PullRequestOpened(ticket, model.PullRequestRef("u"))),
      ),
      #(
        2,
        qcheck.map(
          gen.one_of([
            model.Merged,
            model.Closed,
            model.Abandoned,
            model.StoppedByPerson,
          ]),
          event.Concluded(ticket, _),
        ),
      ),
    ])
  })
}

type Verdict {
  Pass
  Fail
  FailEnvironment
}

fn passes() -> Generator(Verdict) {
  qcheck.from_weighted_generators(#(3, qcheck.return(Pass)), [
    #(1, qcheck.return(Fail)),
    #(1, qcheck.return(FailEnvironment)),
  ])
}

fn check(ticket: TicketId, commit: CommitId, verdict: Verdict) -> Event {
  case verdict {
    Pass ->
      event.CheckFinished(
        ticket,
        event.CheckOk(host.passed(
          commit,
          model.CommandDigest("d"),
          model.EntryId("e"),
        )),
      )
    Fail ->
      event.CheckFinished(
        ticket,
        event.CheckRejected(commit, model.CommandDigest("d"), model.TestFailure),
      )
    FailEnvironment ->
      event.CheckFinished(
        ticket,
        event.CheckRejected(
          commit,
          model.CommandDigest("d"),
          model.EnvironmentFailure,
        ),
      )
  }
}

fn reported(ticket: TicketId, seq: Generator(Int)) -> Generator(Event) {
  qcheck.map3(seq, report_gen(), report_head(), fn(s, report, head) {
    event.Reported(ticket, s, report, head)
  })
}

// Mostly idle reports with no question, since those are what reach a check.
fn report_gen() -> Generator(model.Report) {
  qcheck.from_weighted_generators(
    #(8, qcheck.return(model.Waiting(model.NoQuestion))),
    [
      #(3, qcheck.return(model.Progress)),
      #(1, qcheck.return(model.Waiting(model.Asking(1)))),
      #(1, qcheck.return(model.Blocked)),
      #(1, qcheck.return(model.Failed)),
      #(1, qcheck.return(model.Dropped)),
    ],
  )
}

// Which commits touch protected paths. A commit's diff is a fact about the
// commit, so the host would report the same scope every time it read it, and
// the generator and the invariants read it from one place.
fn scope_of(commit: CommitId) -> model.PathScope {
  case commit {
    CommitId("c2") -> model.ProtectedPathsTouched
    CommitId(_) -> model.ProtectedPathsUntouched
  }
}

fn head_at(commit: CommitId) -> model.Head {
  Head(commit, scope_of(commit))
}

fn report_head() -> Generator(model.Head) {
  qcheck.from_weighted_generators(#(1, qcheck.return(model.NoHead)), [
    #(5, qcheck.map(pool("c", 3), fn(commit) { head_at(CommitId(commit)) })),
  ])
}

// The host's reading of a worker's head, and its reasons for asking a person.
fn observed(ticket: TicketId, seq: Generator(Int)) -> Generator(Event) {
  qcheck.map2(seq, pool("c", 3), fn(s, commit) {
    event.HeadObserved(ticket, s, head_at(CommitId(commit)))
  })
}

fn reviews(ticket: TicketId, commit: Generator(CommitId)) -> Generator(Event) {
  qcheck.map2(
    commit,
    gen.one_of([
      model.NoCheckConfigured,
      model.PublishingOff,
      model.publish_unavailable("no remote"),
    ]),
    fn(c, reason) { event.ReviewRequested(ticket, c, reason) },
  )
}

// The mix follows what the model can accept: a router with nothing offered
// cannot route, and a project with no tickets has none to report on.
fn command(current: State) -> Generator(Event) {
  let routable = case current.offered {
    [] -> 1
    [_, ..] -> 10
  }
  let ticketed = case current.order {
    [] -> 0
    [_, ..] -> 40
  }
  let turn = case list.append(current.offered, current.queue) {
    [] -> 1
    [_, ..] -> 6
  }
  let wakeful = case current.news {
    Some(state.News(waiting: [_, ..], ..)) -> 6
    Some(_) | None -> 1
  }
  let weighted = [
    #(routable, routed(current)),
    #(turn, qcheck.return(event.RouterTurnEnded)),
    #(
      2,
      qcheck.map(trigger_ids(current), fn(t) {
        event.Requeued(t, model.PrincipalId("owner"))
      }),
    ),
    #(10, project_controls(current)),
    #(1, qcheck.return(event.OwnerPostsApart)),
    #(
      wakeful,
      qcheck.from_weighted_generators(#(4, wakes(current)), [
        #(1, says(current)),
      ]),
    ),
    ..case ticketed {
      0 -> []
      weight -> [#(weight, ticket_events(current))]
    }
  ]
  qcheck.from_weighted_generators(#(16, arrival()), weighted)
}

// --- the specification ---------------------------------------------------------------

fn spec() -> statem.Spec(State, Event, Sut) {
  statem.Spec(
    initial: project_state(),
    command:,
    precondition: fn(_, _) { statem.Admit },
    next_model: fn(model, incoming) {
      case engine.apply(model, incoming) {
        Ok(#(next, _)) -> next
        Error(_) -> model
      }
    },
    new_sut: fresh_sut,
    execute:,
    finish:,
    teardown: fn(_) { Nil },
  )
}

fn execute(
  sut: Sut,
  _model: State,
  incoming: Event,
) -> Result(Sut, statem.Violation) {
  case engine.apply(sut.state, incoming) {
    // A refusal leaves the state as it was; the shadow records nothing.
    Error(_) -> Ok(sut)
    Ok(#(next, effects)) -> {
      use _ <- result.try(check_step(sut, incoming, next, effects))
      let after = shadow(sut, incoming, next, effects)
      use _ <- result.try(check_state(after))
      Ok(after)
    }
  }
}

fn finish(sut: Sut, _model: State) -> Result(Nil, statem.Violation) {
  use _ <- result.try(holds(
    ok: engine.replay(project_config(), list.reverse(sut.log)) == Ok(sut.state),
    tag: "replay",
    detail: "replaying the accepted events did not rebuild the state",
  ))
  use _ <- result.try(holds(
    ok: snapshot.decode(project_config(), snapshot.encode(sut.state))
      == Ok(sut.state),
    tag: "snapshot",
    detail: "the state did not read back from its snapshot",
  ))

  // Retention keeps a state that itself reads back, and keeps every ticket
  // that has not ended and every trigger that is not settled.
  let #(kept, _) = snapshot.retire(sut.state, 1_000_000_000)
  use _ <- result.try(holds(
    ok: snapshot.decode(project_config(), snapshot.encode(kept)) == Ok(kept),
    tag: "retire",
    detail: "a retired state did not read back from its snapshot",
  ))
  holds(
    ok: unsettled_kept(sut.state, kept),
    tag: "retire",
    detail: "retention dropped a ticket still open or a trigger still waiting",
  )
}

// Whether every open ticket and every unsettled trigger of `before` is in
// `after`.
fn unsettled_kept(before: State, after: State) -> Bool {
  let tickets =
    dict.values(before.tickets)
    |> list.all(fn(ticket) {
      ticket.outcome != None || dict.has_key(after.tickets, ticket.id)
    })
  let triggers =
    dict.values(before.triggers)
    |> list.all(fn(stored) {
      case stored.fate {
        state.Decided(state.Unrouted(_)) | state.Awaiting | state.Offered ->
          dict.has_key(after.triggers, stored.trigger.id)
        state.Decided(_) -> True
      }
    })
  tickets && triggers
}

// What the shadow learns from an accepted event.
fn shadow(
  sut: Sut,
  incoming: Event,
  next: State,
  effects: List(Effect),
) -> Sut {
  // A request to read a worker's head is outstanding until the host's
  // reading arrives, and the worker is kept until then.
  let asked =
    list.filter_map(effects, fn(effect) {
      case effect {
        event.ObserveHead(ticket, _) -> Ok(ticket)
        _ -> Error(Nil)
      }
    })
  let logged =
    Sut(
      ..sut,
      state: next,
      log: [incoming, ..sut.log],
      awaiting_head: list.append(asked, sut.awaiting_head),
    )

  case incoming {
    event.CheckFinished(ticket, event.CheckOk(proof)) ->
      Sut(
        ..logged,
        passed: dict.insert(sut.passed, ticket, [
          host.commit(proof),
          ..passed_for(sut, ticket)
        ]),
      )
    event.PersonStopped(ticket, _) ->
      Sut(..logged, stopped: [ticket, ..sut.stopped])
    event.RoutedStop(_, ticket) ->
      Sut(..logged, stopped: [ticket, ..sut.stopped])
    event.HeadObserved(ticket, _, _) ->
      Sut(
        ..logged,
        awaiting_head: list.filter(logged.awaiting_head, fn(other) {
          other != ticket
        }),
      )
    event.TriggerArrived(trigger, _) ->
      case explicit_in(next, trigger.id) {
        True ->
          Sut(
            ..logged,
            reached: list.append(
              subscribed(sut.state, trigger.thread),
              logged.reached,
            ),
          )
        False -> logged
      }
    event.RouterOpened(_, note, _, _) ->
      Sut(..logged, reached: [model.ticket_for(note.id), ..logged.reached])
    event.RouterWrote(ticket, _, Some(post)) ->
      case explicit_in(next, post) {
        True -> Sut(..logged, reached: [ticket, ..logged.reached])
        False -> logged
      }
    event.Routed(routing, _) ->
      case explicit_in(next, routing.trigger) {
        True ->
          Sut(..logged, reached: [routed_ticket(routing), ..logged.reached])
        False -> logged
      }
    _ -> logged
  }
}

fn passed_for(sut: Sut, ticket: TicketId) -> List(CommitId) {
  case dict.get(sut.passed, ticket) {
    Ok(found) -> found
    Error(Nil) -> []
  }
}

fn routed_ticket(routing: model.Routing) -> TicketId {
  case routing.kind {
    model.Accept(_) -> model.ticket_for(routing.trigger)
    model.Attach(ticket) -> ticket
    model.Resume(ticket) -> ticket
  }
}

fn subscribed(current: State, thread: model.ThreadId) -> List(TicketId) {
  current.subscriptions
  |> list.filter(fn(link) { link.thread == thread })
  |> list.map(fn(link) { link.ticket })
}

fn explicit_in(current: State, id: TriggerId) -> Bool {
  case state.record(current, id) {
    Ok(stored) ->
      case stored.admission {
        gate.Admitted(model.Explicit, _, _) -> True
        gate.Admitted(model.Inferred, _, _) -> False
        gate.NotAdmitted(_) -> False
      }
    Error(_) -> False
  }
}

// --- invariants over one step ----------------------------------------------------------

fn check_step(
  sut: Sut,
  incoming: Event,
  next: State,
  effects: List(Effect),
) -> Result(Nil, statem.Violation) {
  use _ <- result.try(check_effects(sut, incoming, next, effects))
  use _ <- result.try(check_check_rule(sut, incoming, effects))
  use _ <- result.try(check_routing(sut, incoming, next))
  use _ <- result.try(check_answer(sut, incoming, next, effects))
  use _ <- result.try(check_direct(sut, incoming, next))
  use _ <- result.try(check_news(sut, incoming))
  check_inferred_delivery(sut, incoming, next, effects)
}

// An answer settles its message and does nothing else. The message is a post of
// the owner's that is on the table, or one that its source lets the router answer.
// That one is on the table too, or the owner's post is. The third kind asked for
// work that the router was just told of, which `check_report` looks at.
fn check_answer(
  sut: Sut,
  incoming: Event,
  next: State,
  effects: List(Effect),
) -> Result(Nil, statem.Violation) {
  case incoming, work_of(sut.state, incoming) {
    event.RoutedAnswer(trigger), Some(ticket) ->
      check_report(sut, trigger, ticket, next, effects)
    event.RoutedAnswer(trigger), None -> {
      let owner_there =
        list.any(sut.state.offered, is_owners_post(sut.state, _))
      let allowed = case state.record(sut.state, trigger) {
        Ok(stored) ->
          case is_owners_post(sut.state, trigger) {
            True -> stored.fate == state.Offered
            False ->
              may_ask(stored.trigger.inputs)
              && { stored.fate == state.Offered || owner_there }
          }
        Error(_) -> False
      }
      let settled = case state.record(next, trigger) {
        Ok(stored) -> stored.fate == state.Decided(state.Answered)
        Error(_) -> False
      }
      use _ <- result.try(holds(
        ok: allowed
          && settled
          && effects == []
          && next.tickets == sut.state.tickets
          && !list.contains(next.offered, trigger),
        tag: "answer",
        detail: "an answer did more or less than settle a message that may be answered",
      ))
      holds(
        ok: owner_there || answers_to_agents(sut, trigger) < 3,
        tag: "answer-loop",
        detail: "a thread took a fourth answer to agents with no person in it",
      )
    }
    _, _ -> Ok(Nil)
  }
}

// The ticket that the message an event answers became work of.
fn work_of(before: State, incoming: Event) -> Option(TicketId) {
  case incoming {
    event.RoutedAnswer(trigger) ->
      case state.record(before, trigger) {
        Ok(stored) ->
          case stored.fate {
            state.Decided(state.Accepted(ticket:))
            | state.Decided(state.Attached(ticket:))
            | state.Decided(state.Resumed(ticket:)) -> Some(ticket)
            state.Decided(_) | state.Offered | state.Awaiting -> None
          }
        Error(_) -> None
      }
    _ -> None
  }
}

// An answer to somebody whose message became work follows a wake that named the
// ticket, in the same turn, once for the message. It changes neither the message
// nor the ticket. The turn is read from the log.
fn check_report(
  sut: Sut,
  trigger: TriggerId,
  ticket: TicketId,
  next: State,
  effects: List(Effect),
) -> Result(Nil, statem.Violation) {
  let may_be_told =
    state.record(sut.state, trigger)
    |> result.map(fn(stored) { may_ask(stored.trigger.inputs) })
    |> result.unwrap(False)
  let turn =
    list.take_while(sut.log, fn(past) { past != event.RouterTurnEnded })
  let woken =
    list.any(turn, fn(past) {
      case past {
        event.RouterTold(_, tickets) -> list.contains(tickets, ticket)
        _ -> False
      }
    })

  holds(
    ok: may_be_told
      && woken
      && !list.contains(turn, event.RoutedAnswer(trigger))
      && effects == []
      && next.tickets == sut.state.tickets
      && next.triggers == sut.state.triggers,
    tag: "report",
    detail: "somebody was told of work twice, unasked, or outside the turn about it",
  )
}

// Whether a listed person or agent said it to the project over a source that
// lets it be answered.
fn may_ask(inputs: model.Inputs) -> Bool {
  let said_to_it =
    inputs.answers == model.AnswersAllowed
    && inputs.addressing == model.Addressed
    && { inputs.sender == model.Person || inputs.sender == model.ListedBot }
  let chimed =
    inputs.answers == model.OverheardMayAnswer
    && inputs.addressing == model.Unaddressed
    && inputs.sender == model.Person
  said_to_it || chimed
}

// How many messages of agents that came to the trigger's thread since a person
// last wrote there have been answered, told from the log and not from what the engine keeps.
// It is nothing for a message of a person's, which is not bounded.
fn answers_to_agents(sut: Sut, trigger: TriggerId) -> Int {
  let of = fn(id) {
    state.record(sut.state, id)
    |> result.map(fn(stored) { stored.trigger })
  }
  let sender = fn(id) {
    of(id) |> result.map(fn(found: model.Trigger) { found.inputs.sender })
  }
  let thread = of(trigger) |> result.map(fn(found) { found.thread })

  // The thread's messages since a person's, and of all messages those that were
  // answered. Only the first arrival under an id counts, as a repeat changes
  // nothing.
  let #(recent, answered, _) =
    list.fold(list.reverse(sut.log), #([], [], []), fn(acc, past) {
      let #(recent, answered, seen) = acc
      case past {
        event.TriggerArrived(arrived, _) -> {
          let person =
            { sender(arrived.id) == Ok(model.Owner) }
            || { sender(arrived.id) == Ok(model.Person) }
          let here =
            Ok(arrived.thread) == thread && !list.contains(seen, arrived.id)
          let recent = case here, person {
            True, True -> []
            True, False -> [arrived.id, ..recent]
            False, _ -> recent
          }
          #(recent, answered, [arrived.id, ..seen])
        }
        event.RoutedAnswer(id) -> #(recent, [id, ..answered], seen)
        event.Requeued(id, _) -> #(
          recent,
          list.filter(answered, fn(other) { other != id }),
          seen,
        )
        _ -> acc
      }
    })

  case sender(trigger) {
    Ok(model.ListedBot) ->
      list.count(recent, fn(id) {
        sender(id) == Ok(model.ListedBot)
        && list.contains(answered, id)
        && work_of(sut.state, event.RoutedAnswer(id)) == None
      })
    Ok(_) | Error(_) -> 0
  }
}

fn owned_in(current: State, id: TriggerId) -> Bool {
  case state.record(current, id) {
    Ok(stored) -> stored.trigger.inputs.sender == model.Owner
    Error(_) -> False
  }
}

fn check_effects(
  sut: Sut,
  incoming: Event,
  next: State,
  effects: List(Effect),
) -> Result(Nil, statem.Violation) {
  list.try_each(effects, fn(effect) {
    case effect {
      event.Deliver(ticket, _, trigger) -> {
        use _ <- result.try(holds(
          ok: admitted_in(next, trigger)
            || is_answer([incoming, ..sut.log], ticket, trigger)
            || is_note(next, trigger),
          tag: "deliver",
          detail: "delivered a trigger the gate did not admit",
        ))
        holds(
          ok: !inferred_for_explicit(next, ticket, trigger),
          tag: "steer",
          detail: "inferred text was delivered to a worker with an explicit mandate",
        )
      }
      event.OfferCandidates(triggers) -> check_offer(next, triggers)
      event.StartSession(ticket, _, _, _) ->
        holds(
          ok: !list.contains(sut.stopped, ticket),
          tag: "stopped",
          detail: "a stopped ticket was given an assignment",
        )
      event.RequestCheck(_, _) -> Ok(Nil)
      event.PublishBranch(_, _, _) -> Ok(Nil)
      event.StopSession(_, _) -> Ok(Nil)
      event.ObserveHead(_, _) -> Ok(Nil)
      event.TellRouter(tickets) ->
        holds(
          ok: tickets != []
            && next.router == state.RouterBusy
            && news.telling(next) == tickets,
          tag: "news",
          detail: "a wake went out that the router's turn is not about",
        )
    }
  })
}

// A wake goes out only to a router with nothing in front of it, names only
// tickets that came to rest, and keeps to the hour's limit and the gap. The
// times are read from the log and not from what the engine kept of them.
fn check_news(sut: Sut, incoming: Event) -> Result(Nil, statem.Violation) {
  case incoming {
    event.RouterTold(at, tickets) -> {
      let earlier =
        list.filter_map(sut.log, fn(past) {
          case past {
            event.RouterTold(then, _) if at - then < 3_600_000 -> Ok(at - then)
            _ -> Error(Nil)
          }
        })
      use _ <- result.try(holds(
        ok: list.length(earlier) < 20
          && list.all(earlier, fn(gap) { gap >= 60_000 }),
        tag: "news",
        detail: "the router was woken too often",
      ))
      let waiting =
        option.map(sut.state.news, fn(news) { news.waiting })
        |> option.unwrap([])
      holds(
        ok: sut.state.router == state.RouterIdle
          && sut.state.ceiling == model.CeilingClear
          && list.all(tickets, list.contains(waiting, _)),
        tag: "news",
        detail: "the router was woken for nothing, or in the middle of a turn",
      )
    }
    event.RouterSaid(note, _) -> {
      let earlier =
        list.count(sut.log, fn(past) {
          case past {
            event.RouterSaid(other, _) -> note.at_ms - other.at_ms < 3_600_000
            _ -> False
          }
        })
      holds(
        ok: earlier < 12,
        tag: "news",
        detail: "the router wrote to the owner too often",
      )
    }
    _ -> Ok(Nil)
  }
}

// What waits to be told is at rest and named once, and no ticket is told of more
// often than it may be. An idle router is being told nothing.
fn check_waiting(current: State) -> Result(Nil, statem.Violation) {
  case current.news {
    None -> Ok(Nil)
    Some(kept) -> {
      let resting =
        list.all(kept.waiting, fn(id) {
          case state.ticket(current, id) {
            Ok(ticket) -> {
              let now = state.stage_of(ticket)
              now != stage.Working && now != stage.Queued
            }
            Error(_) -> False
          }
        })
      use _ <- result.try(holds(
        ok: resting && list.unique(kept.waiting) == kept.waiting,
        tag: "news",
        detail: "news of a ticket that is at work, or twice of one",
      ))
      use _ <- result.try(holds(
        ok: kept.telling == [] || current.router == state.RouterBusy,
        tag: "news",
        detail: "an idle router is being told something",
      ))
      holds(
        ok: list.all(dict.values(current.tickets), fn(t) { t.told <= 6 }),
        tag: "news",
        detail: "a ticket woke the router more often than it may",
      )
    }
  }
}

// A person's answer is delivered under the id derived from the ticket and the
// question they echoed, and the gate did not admit it, because it is not a
// trigger: a person typed it into the board. One given after the worker had
// failed waits in the inbox, so a later event may be what delivers it.
fn is_answer(log: List(Event), ticket: TicketId, trigger: TriggerId) -> Bool {
  list.any(log, fn(incoming) {
    case incoming {
      event.Answered(answered, question, _) ->
        answered == ticket && trigger == model.answer_id(ticket, question)
      _ -> False
    }
  })
}

// What the router wrote. The gate admits none of it, and a worker is given it
// as the router's words, whose limits `check_direct` holds.
fn is_note(current: State, trigger: TriggerId) -> Bool {
  case state.record(current, trigger) {
    Ok(stored) -> model.is_note(stored.trigger)
    Error(_) -> False
  }
}

// The router's own acts stay inside what the owner said. A ticket it opens
// holds the mandate of an owner's post, and a post opens a bounded number. It
// reopens nothing without such a post, and nothing a person stopped.
fn check_direct(
  sut: Sut,
  incoming: Event,
  next: State,
) -> Result(Nil, statem.Violation) {
  case incoming {
    event.RouterOpened(post, note, _, _) -> {
      let owned = is_owners_post(sut.state, post)
      let opened =
        dict.values(next.tickets)
        |> list.count(fn(ticket) {
          list.any(ticket.routings, fn(routing) {
            case routing.kind {
              model.Accept(_) -> routing.trigger == post
              model.Attach(_) | model.Resume(_) -> False
            }
          })
        })
      let granted = case state.ticket(next, model.ticket_for(note.id)) {
        Ok(ticket) ->
          ticket.mandate.strength == model.Explicit
          && ticket.mandate.basis == model.FromComposer
        Error(_) -> False
      }
      let repeated = dict.has_key(sut.state.triggers, note.id)
      holds(
        ok: repeated || { owned && granted && opened <= 8 },
        tag: "open",
        detail: "the router opened a ticket the owner's post does not cover",
      )
    }
    event.RouterWrote(id, note, post) -> {
      let ended = case state.ticket(sut.state, id) {
        Ok(ticket) -> ticket.outcome != None
        Error(_) -> True
      }
      let covered = case post {
        Some(named) -> is_owners_post(sut.state, named)
        None -> False
      }
      let unheard = case state.ticket(next, id) {
        Ok(ticket) -> ticket.unheard
        Error(_) -> 0
      }
      let repeated = dict.has_key(sut.state.triggers, note.id)
      holds(
        ok: repeated
          || {
          { !ended || covered }
          && !list.contains(sut.stopped, id)
          && unheard <= 3
        },
        tag: "write",
        detail: "the router reached a worker it may not",
      )
    }
    _ -> Ok(Nil)
  }
}

fn is_owners_post(current: State, id: TriggerId) -> Bool {
  case state.record(current, id) {
    Ok(stored) ->
      stored.trigger.inputs.sender == model.Owner
      && stored.trigger.thread.value == id.value
    Error(_) -> False
  }
}

// Whether the trigger is one the gate admitted as inferred and the ticket
// holds an explicit mandate.
fn inferred_for_explicit(
  current: State,
  ticket: TicketId,
  trigger: TriggerId,
) -> Bool {
  case state.ticket(current, ticket) {
    Ok(found) ->
      found.mandate.strength == model.Explicit
      && strength_in(current, trigger) == Some(model.Inferred)
    Error(_) -> False
  }
}

fn admitted_in(current: State, id: TriggerId) -> Bool {
  case state.record(current, id) {
    Ok(stored) ->
      case stored.admission {
        gate.Admitted(_, _, _) -> True
        gate.NotAdmitted(_) -> False
      }
    Error(_) -> False
  }
}

fn check_offer(
  next: State,
  triggers: List(TriggerId),
) -> Result(Nil, statem.Violation) {
  use _ <- result.try(holds(
    ok: list.length(triggers) <= 20 && triggers != [],
    tag: "offer",
    detail: "a batch must hold between one and twenty candidates",
  ))
  use _ <- result.try(holds(
    ok: list.all(triggers, fn(id) { admitted_in(next, id) }),
    tag: "deliver",
    detail: "offered a trigger the gate did not admit",
  ))

  // A batch that holds any of the owner's posts holds nothing else, and one that
  // holds none leaves none of them waiting.
  let owned = list.filter(triggers, owned_in(next, _))
  let left = list.filter(next.queue, owned_in(next, _))
  use _ <- result.try(holds(
    ok: next.offering == state.OffersTogether
      || owned == triggers
      || { owned == [] && left == [] },
    tag: "apart",
    detail: "an owner's post shared a batch or waited behind one",
  ))

  // Explicit first: once an inferred candidate appears, no explicit follows.
  let flags = list.map(triggers, fn(id) { explicit_in(next, id) })
  holds(
    ok: flags
      == list.append(
      list.filter(flags, fn(f) { f }),
      list.filter(flags, fn(f) { !f }),
    ),
    tag: "offer",
    detail: "an inferred candidate was offered ahead of an explicit one",
  )
}

// A check is requested exactly when a worker is idle with no question and an
// unchecked head free of protected paths.
fn check_check_rule(
  sut: Sut,
  incoming: Event,
  effects: List(Effect),
) -> Result(Nil, statem.Violation) {
  let requested =
    list.filter_map(effects, fn(effect) {
      case effect {
        event.RequestCheck(ticket, commit) -> Ok(#(ticket, commit))
        _ -> Error(Nil)
      }
    })

  case incoming, idle_head(incoming) {
    // A person's re-run asks for the check of the commit that already failed,
    // and only the head's.
    event.RecheckRequested(ticket, _), _ ->
      holds(
        ok: case state.ticket(sut.state, ticket) {
          Ok(found) ->
            requested
            == [#(ticket, option.unwrap(found.head, CommitId("none")))]
          Error(_) -> False
        },
        tag: "check",
        detail: "a re-run asked for something other than the head's check",
      )
    _, Some(#(ticket, commit)) -> {
      let unchecked = case state.ticket(sut.state, ticket) {
        Ok(found) -> found.last_checked != Some(commit)
        Error(_) -> False
      }
      holds(
        ok: requested
          == case unchecked {
          True -> [#(ticket, commit)]
          False -> []
        },
        tag: "check",
        detail: "a check was requested, or skipped, against the rule",
      )
    }
    _, None ->
      holds(
        ok: requested == [],
        tag: "check",
        detail: "a check was requested by something other than an idle report",
      )
  }
}

// The ticket and commit of an idle worker's head that is free of protected
// paths, whether it arrived with the report or was read by the host after it.
// Both are the moments the check rule may request a check, and a head that
// touches a protected path is never among them.
fn idle_head(incoming: Event) -> Option(#(TicketId, CommitId)) {
  case incoming {
    event.Reported(
      ticket,
      _,
      model.Waiting(model.NoQuestion),
      Head(commit, model.ProtectedPathsUntouched),
    ) -> Some(#(ticket, commit))
    event.HeadObserved(ticket, _, Head(commit, model.ProtectedPathsUntouched)) ->
      Some(#(ticket, commit))
    _ -> None
  }
}

// An inferred trigger reaches a subscribed worker only when the gate would
// let it be accepted.
fn check_inferred_delivery(
  sut: Sut,
  incoming: Event,
  next: State,
  effects: List(Effect),
) -> Result(Nil, statem.Violation) {
  case incoming {
    event.TriggerArrived(trigger, _) -> {
      let delivered =
        list.any(effects, fn(effect) {
          case effect {
            event.Deliver(_, _, id) -> id == trigger.id
            _ -> False
          }
        })
      let rule = option.map(trigger.inputs.rule, fn(matched) { matched.rule })
      let pair = state.pair(sut.state, trigger.source, rule, trigger.at_ms)

      case delivered, strength_in(next, trigger.id) {
        True, Some(model.Inferred) ->
          holds(
            ok: gate.acceptance(model.Inferred, pair) == gate.Proceed,
            tag: "inferred",
            detail: "an inferred trigger was delivered without the gate's say-so",
          )
        _, _ -> Ok(Nil)
      }
    }
    _ -> Ok(Nil)
  }
}

// Inferred work moves only on the gate's say-so, and only a person's explicit
// message stops a ticket.
fn check_routing(
  sut: Sut,
  incoming: Event,
  next: State,
) -> Result(Nil, statem.Violation) {
  case incoming {
    event.Routed(routing, _) ->
      case
        strength_in(sut.state, routing.trigger),
        decided_work(next, routing.trigger)
      {
        Some(model.Inferred), True ->
          check_gate_proceeds(sut.state, routing.trigger)
        _, _ -> Ok(Nil)
      }
    event.RoutedStop(trigger, _) ->
      holds(
        ok: strength_in(sut.state, trigger) == Some(model.Explicit),
        tag: "stop",
        detail: "a ticket was stopped on a trigger that is not a person's explicit message",
      )
    _ -> Ok(Nil)
  }
}

fn strength_in(current: State, id: TriggerId) -> Option(model.Strength) {
  case state.record(current, id) {
    Ok(stored) ->
      case stored.admission {
        gate.Admitted(strength, _, _) -> Some(strength)
        gate.NotAdmitted(_) -> None
      }
    Error(_) -> None
  }
}

// Whether the routed trigger turned into work: accepted, attached or resumed.
fn decided_work(next: State, id: TriggerId) -> Bool {
  case state.record(next, id) {
    Ok(stored) ->
      case stored.fate {
        state.Decided(state.Accepted(_)) -> True
        state.Decided(state.Attached(_)) -> True
        state.Decided(state.Resumed(_)) -> True
        state.Decided(_) -> False
        state.Awaiting -> False
        state.Offered -> False
      }
    Error(_) -> False
  }
}

fn check_gate_proceeds(
  before: State,
  id: TriggerId,
) -> Result(Nil, statem.Violation) {
  case state.record(before, id) {
    Error(_) -> Ok(Nil)
    Ok(stored) -> {
      let trigger = stored.trigger
      let rule = option.map(trigger.inputs.rule, fn(matched) { matched.rule })
      let pair = state.pair(before, trigger.source, rule, trigger.at_ms)
      holds(
        ok: gate.acceptance(model.Inferred, pair) == gate.Proceed
          || stored.fate != state.Offered,
        tag: "inferred",
        detail: "inferred work moved without a rule, and Auto with a verdict or Limited with room",
      )
    }
  }
}

// --- invariants over a state -------------------------------------------------------------

fn check_state(sut: Sut) -> Result(Nil, statem.Violation) {
  let current = sut.state
  use _ <- result.try(check_slots(current))
  use _ <- result.try(check_tickets(sut))
  use _ <- result.try(check_triggers(current))
  use _ <- result.try(check_overheard(current))
  check_waiting(current)
}

fn is_inferred(stored: state.TriggerRecord) -> Bool {
  case stored.admission {
    gate.Admitted(model.Inferred, _, _) -> True
    gate.Admitted(model.Explicit, _, _) | gate.NotAdmitted(_) -> False
  }
}

// Nobody asked anything with an overheard message, so no person ever has to
// look at one that the router said nothing about.
fn check_overheard(current: State) -> Result(Nil, statem.Violation) {
  let waits = fn(stored: state.TriggerRecord) {
    let inputs = stored.trigger.inputs
    let overheard =
      is_inferred(stored)
      && inputs.addressing == model.Unaddressed
      && {
        inputs.answers == model.Overheard
        || inputs.answers == model.OverheardMayAnswer
      }
    case stored.fate {
      state.Decided(state.Unrouted(state.NoDecision(_))) -> overheard
      state.Decided(_) | state.Offered | state.Awaiting -> False
    }
  }
  holds(
    ok: !list.any(dict.values(current.triggers), waits),
    tag: "overheard",
    detail: "an overheard message was left for a person",
  )
}

fn check_slots(current: State) -> Result(Nil, statem.Violation) {
  let general = state.slots_used(current, state.General)
  let reserved = state.slots_used(current, state.Reserved)
  use _ <- result.try(holds(
    ok: general <= current.config.max_workers && reserved <= 1,
    tag: "slots",
    detail: "slots used: general "
      <> int.to_string(general)
      <> ", reserved "
      <> int.to_string(reserved),
  ))
  holds(
    ok: general + reserved <= current.config.max_workers + 1,
    tag: "slots",
    detail: "live assignments passed max_workers plus one",
  )
}

fn check_tickets(sut: Sut) -> Result(Nil, statem.Violation) {
  list.try_each(dict.values(sut.state.tickets), fn(ticket) {
    use _ <- result.try(check_readiness(sut, ticket))
    use _ <- result.try(check_withdrawal(ticket))
    use _ <- result.try(check_rest(sut, ticket))
    use _ <- result.try(check_ended(ticket))
    use _ <- result.try(check_working(ticket))
    use _ <- result.try(check_actions(sut, ticket))
    use _ <- result.try(check_next_step(sut, ticket))
    use _ <- result.try(check_inbox(sut.state, ticket))
    check_reserved(sut, ticket)
  })
}

// No open ticket is stuck: whatever state the engine reaches, an unfinished
// ticket has somebody to take its next step. That is a worker (`queued`, or
// `working`), a person (the stage needs one, so the board says so), or the
// host, which owes the ticket a head reading, a check verdict or a publish.
// The host's debts are read off the state and the shadow, because each is a
// ledger row that is kept until it is settled: a head read is outstanding in
// `awaiting_head`, a check is owed while the head was requested and nothing
// has judged it, and a vouched ticket's publish or pull request is the
// host's. What this cannot say is that the host will honour its debt, which
// is the host's tests' to show; it says that no state exists in which nobody
// is named.
//
// One state is exempt, and the exemption is the limit of this check. An
// assignment ended by `AssignmentEnded` as exited or crashed, with the worker
// idle and nothing owed, reads `idle` and nobody owes it anything. The host
// never sends that event: a session that dies goes through `WorkerFailed`,
// which reads `person/failed`, and a session at rest is ended by the engine
// itself. So the state is reachable only by an event nothing produces, and the
// check does not hold the engine to it.
fn check_next_step(
  sut: Sut,
  ticket: state.Ticket,
) -> Result(Nil, statem.Violation) {
  let open = ticket.outcome == None && ticket.authority == state.Granted
  let stage = state.stage_of(ticket)
  let somebody = case stage {
    stage.Queued | stage.Working -> True
    stage.Idle -> host_owes(sut, ticket) || ended_unreported(ticket)
    stage.PersonDelivery
    | stage.PersonAnswer
    | stage.PersonReview
    | stage.PersonBlocked
    | stage.PersonFailed
    | stage.PersonCheck -> True
    stage.StageEnded(_) -> True
  }
  holds(
    ok: !open || somebody,
    tag: "stuck",
    detail: "the open ticket "
      <> ticket.id.value
      <> " reads "
      <> stage.to_string(stage)
      <> " and nobody owes it a next step",
  )
}

// Whether the latest assignment ended as the host never ends one.
fn ended_unreported(ticket: state.Ticket) -> Bool {
  case ticket.assignments {
    [latest, ..] ->
      latest.status == state.AssignmentDone(model.SessionExited)
      || latest.status == state.AssignmentDone(model.SessionCrashed)
    [] -> False
  }
}

// Whether the host owes an idle ticket a reading, a verdict or a publish.
fn host_owes(sut: Sut, ticket: state.Ticket) -> Bool {
  let reading = list.contains(sut.awaiting_head, ticket.id)
  let verdict = case ticket.head {
    Some(head) ->
      ticket.readiness == readiness.InProgress
      && ticket.last_checked == Some(head)
      && ticket.rejected == None
      && ticket.review == None
    None -> False
  }
  let vouched = case ticket.readiness {
    readiness.Ready(_) | readiness.Published(_, _) -> True
    readiness.InProgress | readiness.AwaitingReview -> False
  }
  reading || verdict || vouched
}

// An explicit ticket's inbox never holds inferred text, so a worker that starts
// later is not given what a live one was refused.
fn check_inbox(
  current: State,
  ticket: state.Ticket,
) -> Result(Nil, statem.Violation) {
  holds(
    ok: !list.any(ticket.inbox, fn(waiting) {
      inferred_for_explicit(current, ticket.id, waiting)
    }),
    tag: "steer",
    detail: "an explicit ticket's inbox holds inferred text",
  )
}

// The actions the engine lists for a ticket are exactly the ones whose event it
// would accept and act on. A client that shows a button for a listed action
// never offers one the engine refuses, and never hides one it would take.
fn check_actions(
  sut: Sut,
  ticket: state.Ticket,
) -> Result(Nil, statem.Violation) {
  let listed = action.available(ticket)
  let everything = [
    action.Answer,
    action.Close,
    action.Retry,
    action.Recheck,
    action.Publish,
    action.Stop,
  ]

  list.try_each(everything, fn(each) {
    let accepted = case engine.apply(sut.state, event_for(ticket, each)) {
      Ok(#(next, effects)) -> next != sut.state || effects != []
      Error(_) -> False
    }
    holds(
      ok: list.contains(listed, each) == accepted,
      tag: "actions",
      detail: "the action "
        <> action.word(each)
        <> " is listed or accepted but not both on ticket "
        <> ticket.id.value,
    )
  })
}

// The event a person's action sends for a ticket as it stands.
fn event_for(ticket: state.Ticket, each: action.Action) -> Event {
  let person = model.PrincipalId("owner")
  case each {
    action.Answer ->
      case ticket.question {
        model.Asking(number) -> event.Answered(ticket.id, number, person)
        model.NoQuestion -> event.Answered(ticket.id, 0, person)
      }
    action.Close -> event.PersonClosed(ticket.id, person)
    action.Retry -> event.RetryRequested(ticket.id, person)
    action.Recheck -> event.RecheckRequested(ticket.id, person)
    action.Publish ->
      event.PersonPublished(
        ticket.id,
        person,
        option.unwrap(ticket.head, CommitId("none")),
      )
    action.Stop -> event.PersonStopped(ticket.id, person)
  }
}

// However a ticket ended, whether a person stopped or closed it, a pull
// request concluded it or its worker let it go, nothing of it still holds a
// slot.
fn check_ended(ticket: state.Ticket) -> Result(Nil, statem.Violation) {
  holds(
    ok: ticket.outcome == None || state.active_assignment(ticket) == None,
    tag: "ended",
    detail: "an ended ticket still holds a slot",
  )
}

// A person is not told to review work a running worker is still changing. The
// worker is changing it when its assignment runs and either a person has spoken
// to it since its last report, or it has reported nothing or only progress.
// Whatever the ticket's readiness or pull request, such a ticket reads working,
// unless an input failed to reach it or a question is open, which outrank both.
fn check_working(ticket: state.Ticket) -> Result(Nil, statem.Violation) {
  let running = case state.active_assignment(ticket) {
    Some(assignment) -> assignment.status == state.AssignmentRunning
    None -> False
  }
  let latest_is_open =
    ticket.latest == None || ticket.latest == Some(model.Progress)
  let changing = running && { ticket.heard != model.Silent || latest_is_open }
  let facts = state.facts(ticket)
  let in_review = facts.review != stage.NotInReview
  let unobstructed =
    ticket.outcome == None
    && facts.delivery == stage.DeliveryClear
    && ticket.question == model.NoQuestion

  holds(
    ok: !{ changing && in_review && unobstructed }
      || state.stage_of(ticket) == stage.Working,
    tag: "working",
    detail: "a ticket is not working while its worker is at work on "
      <> ticket.id.value,
  )
}

// A ticket in review, ready or published whose worker last reported idle with
// no question, and who nobody has spoken to since, is not working, so its
// assignment must have ended. The one exception is the moment between the idle
// report and the host's reading of the head: the head may have moved, and the
// worker stays to hear the verdict on the new one.
fn check_rest(sut: Sut, ticket: state.Ticket) -> Result(Nil, statem.Violation) {
  let waiting_for_person = ticket.readiness != readiness.InProgress
  let idle =
    ticket.latest == Some(model.Waiting(model.NoQuestion))
    && ticket.question == model.NoQuestion
    && ticket.heard == model.Silent
  let open = ticket.outcome == None && ticket.authority == state.Granted
  let resting = waiting_for_person && idle && open

  holds(
    ok: !resting
      || state.active_assignment(ticket) == None
      || list.contains(sut.awaiting_head, ticket.id),
    tag: "rest",
    detail: "an idle worker whose work waits for a person still holds a slot",
  )
}

fn check_readiness(
  sut: Sut,
  ticket: state.Ticket,
) -> Result(Nil, statem.Violation) {
  case ticket.readiness {
    readiness.Ready(proof) -> {
      use _ <- result.try(holds(
        ok: list.contains(passed_for(sut, ticket.id), host.commit(proof))
          && ticket.head == Some(host.commit(proof)),
        tag: "ready",
        detail: "a ticket is Ready without a passing check at its head",
      ))

      // A commit that touches a protected path is never checked, so it is
      // never vouched for.
      holds(
        ok: scope_of(host.commit(proof)) == model.ProtectedPathsUntouched,
        tag: "protected",
        detail: "a ticket is Ready at a commit that touches protected paths",
      )
    }
    readiness.Published(_, commit) ->
      holds(
        ok: ticket.head == Some(commit),
        tag: "ready",
        detail: "a published commit is not the ticket's head",
      )
    readiness.InProgress -> Ok(Nil)
    readiness.AwaitingReview -> Ok(Nil)
  }
}

fn check_withdrawal(ticket: state.Ticket) -> Result(Nil, statem.Violation) {
  case ticket.authority {
    state.Granted -> Ok(Nil)
    state.Withdrawn(_) ->
      holds(
        ok: ticket.outcome == Some(model.StoppedByPerson)
          && ticket.demand == model.Satisfied
          && ticket.inbox == [],
        tag: "stopped",
        detail: "a withdrawn ticket still wants a session",
      )
  }
}

fn check_reserved(
  sut: Sut,
  ticket: state.Ticket,
) -> Result(Nil, statem.Violation) {
  list.try_each(ticket.assignments, fn(assignment) {
    case assignment.slot {
      state.General -> Ok(Nil)
      state.Reserved ->
        holds(
          ok: assignment.wanted == model.ByPerson
            && list.contains(sut.reached, ticket.id),
          tag: "reserved",
          detail: "the reserved slot served something other than a person's message",
        )
    }
  })
}

fn check_triggers(current: State) -> Result(Nil, statem.Violation) {
  use _ <- result.try(
    list.try_each(dict.values(current.triggers), fn(stored) {
      case stored.admission, stored.fate {
        gate.Admitted(model.Explicit, _, _), state.Decided(state.Shed) ->
          Error(violation("shed", "an explicit trigger was shed"))
        _, _ -> Ok(Nil)
      }
    }),
  )
  use _ <- result.try(holds(
    ok: list.all(list.append(current.queue, current.offered), fn(id) {
      admitted_in(current, id)
    }),
    tag: "queue",
    detail: "a trigger the gate did not admit reached the router's queue",
  ))
  use _ <- result.try(holds(
    ok: list.all(current.queue, fn(id) { !list.contains(current.offered, id) }),
    tag: "queue",
    detail: "a trigger is both queued and offered",
  ))
  use _ <- result.try(holds(
    ok: current.router == state.RouterBusy || current.offered == [],
    tag: "stranded",
    detail: "an idle router still holds candidates nobody will free",
  ))
  check_offers(current)
}

// The router's second chances are bounded, and no candidate is dropped on the
// way: every queued trigger is in the queue and every offered one is on the
// router's table, and a trigger left unrouted has been offered exactly as many
// times as the bound allows, so it was not given up on early.
fn check_offers(current: State) -> Result(Nil, statem.Violation) {
  list.try_each(dict.values(current.triggers), fn(stored) {
    let id = stored.trigger.id
    let offers = state.offer_count(current, id)
    use _ <- result.try(holds(
      ok: offers <= queue.max_offers,
      tag: "unrouted",
      detail: "a trigger was offered more than the bound allows",
    ))
    case stored.fate {
      state.Awaiting ->
        holds(
          ok: list.contains(current.queue, id),
          tag: "limbo",
          detail: "a waiting trigger is not in the queue",
        )
      state.Offered ->
        holds(
          ok: list.contains(current.offered, id),
          tag: "limbo",
          detail: "an offered trigger is not on the router's table",
        )
      state.Decided(state.Unrouted(state.NoDecision(counted))) ->
        holds(
          ok: counted == queue.max_offers && offers == counted,
          tag: "unrouted",
          detail: "a trigger was left unrouted before its offers were spent",
        )
      state.Decided(_) -> Ok(Nil)
    }
  })
}

// --- the tests -------------------------------------------------------------------------

const seed = 20_261_101

fn config() -> statem.Config {
  statem.default_config(seed:)
  |> statem.with_test_count(3000)
  |> statem.with_max_commands(70)
}

fn describe(incoming: Event) -> String {
  string.inspect(incoming)
}

pub fn the_engine_keeps_every_invariant_over_random_event_sequences_test() {
  case statem.check(spec(), config()) {
    Ok(Nil) -> Nil
    Error(failure) -> panic as statem.report(failure, describe)
  }
}

// Two rooms full of agents that ask, one person who sometimes speaks and a router
// that answers all it can. The mix above rarely gives one thread enough answers to
// meet the bound, so the same invariants run over this one.
fn talk(current: State) -> Generator(Event) {
  let fresh = "q" <> int.to_string(dict.size(current.triggers))
  let said = fn(sender, actor) {
    qcheck.map(pool("th", 2), fn(thread) {
      event.TriggerArrived(
        world.asking(fresh, thread, actor, sender),
        world.bot,
      )
    })
  }
  let answers = case current.offered {
    [] -> said(model.ListedBot, "scout")
    offered -> qcheck.map(gen.one_of(offered), event.RoutedAnswer)
  }

  qcheck.from_weighted_generators(#(10, answers), [
    #(8, said(model.ListedBot, "scout")),
    #(1, said(model.Person, "pat")),
    #(6, qcheck.return(event.RouterTurnEnded)),
    #(1, qcheck.return(event.TriggerArrived(world.owner(fresh), world.bot))),
    #(2, qcheck.map(trigger_ids(current), event.RoutedAnswer)),
    #(
      1,
      qcheck.map(trigger_ids(current), event.Requeued(
        _,
        model.PrincipalId("owner"),
      )),
    ),
  ])
}

pub fn agents_that_answer_each_other_come_to_rest_test() {
  let talking = statem.Spec(..spec(), command: talk)
  case statem.check(talking, config()) {
    Ok(Nil) -> Nil
    Error(failure) -> panic as statem.report(failure, describe)
  }
}

// People and an agent ask for work in two threads, and a worker that stops is
// reported to them. Random events seldom get that far, so the same invariants run
// over this script too.
fn ask_for_work(current: State) -> Generator(Event) {
  let fresh = "w" <> int.to_string(dict.size(current.triggers))
  let asked =
    qcheck.map(pool("th", 2), fn(thread) {
      event.TriggerArrived(
        world.asking(fresh, thread, "pat", model.Person),
        world.bot,
      )
    })
  let onto = case current.order {
    [] -> qcheck.return(model.Accept(model.title("t")))
    [_, ..] ->
      qcheck.from_weighted_generators(
        #(1, qcheck.return(model.Accept(model.title("t")))),
        [#(3, qcheck.map(gen.one_of(current.order), model.Attach))],
      )
  }
  let routes = case current.offered {
    [] -> asked
    [_, ..] as offered ->
      qcheck.map2(gen.one_of(offered), onto, fn(id, kind) {
        route(id, kind, None)
      })
  }
  let works = case current.order {
    [] -> asked
    [_, ..] as tickets ->
      qcheck.map2(
        gen.one_of(tickets),
        gen.one_of([model.Waiting(model.NoQuestion), model.Progress]),
        fn(ticket, status) { event.Reported(ticket, 1, status, model.NoHead) },
      )
  }
  let lives = case current.order {
    [] -> asked
    [_, ..] as tickets ->
      qcheck.map(gen.one_of(tickets), event.AssignmentLive(_, 1))
  }

  // Any message may be tried, and one that waits to be told more often.
  let askers = list.flat_map(news.telling(current), news.askers(current, _))
  let reports = case askers {
    [] -> trigger_ids(current)
    [_, ..] ->
      gen.one_of(list.flatten([askers, askers, dict.keys(current.triggers)]))
  }

  qcheck.from_weighted_generators(#(2, asked), [
    #(6, routes),
    #(3, lives),
    #(6, works),
    #(5, wakes(current)),
    #(6, qcheck.map(reports, event.RoutedAnswer)),
    #(2, qcheck.return(event.RouterTurnEnded)),
  ])
}

pub fn whoever_asked_for_work_is_told_once_a_turn_test() {
  let asking = statem.Spec(..spec(), command: ask_for_work)
  case statem.check(asking, config()) {
    Ok(Nil) -> Nil
    Error(failure) -> panic as statem.report(failure, describe)
  }

  // The script has to get there, and as far as two threads told in one turn.
  let most =
    list.map(counted(1000), fn(run) {
      statem.commands(asking, config(), run)
      |> list.fold(#(project_state(), 0), fn(acc, incoming) {
        let #(current, most) = acc
        case engine.apply(current, incoming) {
          Ok(#(next, _)) -> #(next, int.max(most, told_now(next)))
          Error(_) -> acc
        }
      })
      |> fn(acc) { acc.1 }
    })
  assert list.any(most, fn(count) { count == 1 })
  assert list.any(most, fn(count) { count > 1 })
}

// How many messages the router has answered in a turn about their work.
fn told_now(current: State) -> Int {
  option.map(current.news, fn(kept) { list.length(kept.reported) })
  |> option.unwrap(0)
}

// The generator must reach the states the invariants are about, or the check
// above could pass without ever testing them.
pub fn the_generator_reaches_the_states_the_invariants_guard_test() {
  let runs = counted(3000)
  let finals =
    list.flat_map(runs, fn(run) {
      let commands = statem.commands(spec(), config(), run)
      let #(_, states) =
        list.fold(commands, #(project_state(), []), fn(acc, incoming) {
          let #(current, seen) = acc
          case engine.apply(current, incoming) {
            Ok(#(next, effects)) -> #(next, [#(next, effects), ..seen])
            Error(_) -> acc
          }
        })
      states
    })
  let any_state = fn(found: fn(State) -> Bool) {
    list.any(finals, fn(pair) { found(pair.0) })
  }
  let any_effect = fn(found: fn(Effect) -> Bool) {
    list.any(finals, fn(pair) { list.any(pair.1, found) })
  }
  let tickets = fn(current: State, found: fn(state.Ticket) -> Bool) {
    list.any(dict.values(current.tickets), found)
  }

  assert any_state(fn(s) { tickets(s, fn(t) { t.authority != state.Granted }) })
    as "a stopped ticket"
  assert any_state(fn(s) {
    tickets(s, fn(t) {
      case t.readiness {
        readiness.Ready(_) -> True
        _ -> False
      }
    })
  })
    as "a ready ticket"
  assert any_state(fn(s) {
    list.any(dict.values(s.triggers), fn(r) {
      r.fate == state.Decided(state.Shed)
    })
  })
    as "a shed trigger"
  assert any_state(fn(s) { state.slots_used(s, state.Reserved) > 0 })
    as "the reserved slot in use"
  assert any_state(fn(s) {
    tickets(s, fn(t) { t.mandate.strength == model.Inferred })
  })
    as "an inferred ticket"
  assert any_state(fn(s) {
    tickets(s, fn(t) {
      t.mandate.strength == model.Explicit
      && list.any(s.subscriptions, fn(link) {
        link.ticket == t.id
        && case dict.get(s.threads, link.thread) {
          Ok(thread) ->
            list.any(thread.entries, fn(entry) {
              entry.reception == model.Received
              && strength_in(s, entry.trigger) == Some(model.Inferred)
            })
          Error(Nil) -> False
        }
      })
    })
  })
    as "inferred text admitted on an explicit ticket's thread"
  assert any_state(fn(s) {
    tickets(s, fn(t) { t.origin.value == "n1" || t.origin.value == "n2" })
  })
    as "a ticket the router opened"
  assert any_state(fn(s) { tickets(s, fn(t) { t.unheard == 3 }) })
    as "a worker that has heard all the notes it may"
  assert any_state(fn(s) { news.telling(s) != [] })
    as "a router woken with news"
  assert any_state(fn(s) { tickets(s, fn(t) { t.told > 0 }) })
    as "a ticket the router was told of"
  assert any_state(fn(s) { news.open_question(s) != None })
    as "a question to the owner"
  assert any_effect(fn(e) {
    case e {
      event.RequestCheck(_, _) -> True
      _ -> False
    }
  })
    as "a check request"
  assert any_effect(fn(e) {
    case e {
      event.OfferCandidates([_, _, ..]) -> True
      _ -> False
    }
  })
    as "a batch of several candidates"
  assert any_effect(fn(e) {
    case e {
      event.ObserveHead(_, _) -> True
      _ -> False
    }
  })
    as "a request to read a worker's head"
  assert any_effect(fn(e) {
    case e {
      event.PublishBranch(_, _, _) -> True
      _ -> False
    }
  })
    as "a branch to publish"
  assert any_state(fn(s) {
    tickets(s, fn(t) { state.stage_of(t) == stage.PersonCheck })
  })
    as "a failed check that waits for a person"
  assert any_state(fn(s) {
    tickets(s, fn(t) {
      case t.rejected {
        Some(found) -> found.handling == model.WorkerTold
        None -> False
      }
    })
  })
    as "a failed check handed to its worker"
  assert any_state(fn(s) { state.unrouted(s) != [] }) as "an unrouted candidate"
  assert any_state(fn(s) {
    list.any(dict.values(s.triggers), fn(r) {
      r.fate == state.Decided(state.Answered)
    })
  })
    as "an answered post"
  assert any_state(fn(s) {
    list.any(dict.values(s.triggers), fn(r) {
      r.fate == state.Decided(state.Answered)
      && r.trigger.inputs.sender == model.Person
    })
  })
    as "an answered teammate"
  assert any_state(fn(s) {
    list.any(dict.values(s.triggers), fn(r) {
      r.fate == state.Decided(state.Answered)
      && r.trigger.inputs.sender == model.ListedBot
    })
  })
    as "an answered agent"
  assert list.any(finals, fn(pair) {
    { pair.0 }.offering == state.OwnerPostsFirst
    && { pair.0 }.queue != []
    && list.any(pair.1, fn(e) {
      case e {
        event.OfferCandidates([first, ..]) -> owned_in(pair.0, first)
        _ -> False
      }
    })
  })
    as "a batch of the owner's posts with others left waiting"
  assert any_state(fn(s) {
    tickets(s, fn(t) {
      list.any(t.assignments, fn(each) {
        each.status == state.AssignmentDone(model.SessionRested)
      })
    })
  })
    as "a worker that came to rest"
  assert any_state(fn(s) {
    tickets(s, fn(t) { t.review != None && t.readiness != readiness.InProgress })
  })
    as "a ticket the host sent to a person"
  assert any_state(fn(s) {
    tickets(s, fn(t) {
      t.head != None && t.readiness == readiness.AwaitingReview
    })
  })
    as "a protected head waiting for review"
  assert any_state(fn(s) {
    tickets(s, fn(t) {
      state.facts(t).review != stage.NotInReview
      && state.active_assignment(t) != None
      && state.stage_of(t) == stage.Working
    })
  })
    as "a ticket in review whose worker is at work"
}
