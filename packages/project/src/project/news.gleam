//// What the router is told without anybody writing to it: that a ticket's work
//// has come to rest (protocol-change/146). It is also where the router's own
//// words to the owner are counted.
////
//// A router that only wakes for a message learns what a worker found when
//// somebody asks. So the tickets whose work stopped, for whatever reason, are
//// kept as **news**, and the host wakes the router with them. The text is the
//// host's, written from the tickets as they are when it is sent, so news is a
//// list of ids and nothing here can go out of date.
////
//// Every wake costs a model turn, and a worker that answers each message of the
//// router's would have the two of them talk for good. The bounds are these.
////
//// - Only a ticket that came to rest is news: one that needs a person, ended or
////   went idle. A worker that says `progress` wakes nobody.
//// - What the owner or the router did to a ticket is no news to the router, and
////   neither is a ticket that has gone back to work before the router was told.
//// - A wake comes at least `min_gap_ms` after the last, and an hour holds
////   `max_wakes`. Tickets that come to rest together share one.
//// - A ticket is in at most `max_per_ticket` wakes until a person speaks to it.
//// - The router has one thing in front of it at a time. A wake waits for the turn
////   that is under way, and candidates wait for a wake's.
//// - A project at its token ceiling wakes nobody.
////
//// Somebody whose message became a ticket may have asked from a place the owner
//// lets the router answer in. They hear nothing of the work unless the router
//// writes to them, so a wake about the ticket also opens its `askers` to one
//// answer each (protocol-change/171). The bounds on wakes bound those too.
////
//// The engine holds the bounds and has no clock, so the event carries the time,
//// and the host asks `due` when to send one.
////
//// ## Flow
////
//// `begin` → `follow` → `due` → `tell` → `askers` → `report` → `heard`
////
//// `follow` runs after every event and compares the tickets before and after it.
//// `say` and `answered` are the router's words to the owner, which wake nobody.

import gleam/bool
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import project/asking
import project/event.{type Event, type Intent}
import project/model.{type TicketId, type TriggerId}
import project/stage
import project/state.{
  type State, type Step, type Ticket, type TriggerRecord, News, State, Ticket,
}

/// The shortest time between two wakes, in milliseconds.
pub const min_gap_ms = 60_000

/// The most wakes in an hour.
pub const max_wakes = 20

/// The most wakes that name a ticket before a person speaks to it.
pub const max_per_ticket = 6

/// The most tickets one wake names. The rest go in the next.
pub const max_named = 20

/// The most messages the router writes to the owner in an hour.
pub const max_said = 12

/// How far back the hour's limits look, in milliseconds.
const hour_ms = 3_600_000

/// Start keeping news. A ledger from before the rule has none, so that a project
/// does not begin by telling its router about every ticket it ever had.
///
/// ## Examples
///
/// ```gleam
/// // -> a state whose `news` is `Some` with nothing in it
/// ```
pub fn begin(current: State) -> State {
  // A second beginning would forget what the first one kept.
  case current.news {
    Some(_) -> current
    None ->
      State(
        ..current,
        news: Some(News(
          waiting: [],
          telling: [],
          reported: [],
          told_ms: [],
          said_ms: [],
          asking: None,
        )),
      )
  }
}

/// The state after an event, with what the event made news. `before` is the state
/// the event was applied to and `after` what it led to.
///
/// ## Examples
///
/// ```gleam
/// // -> `after` with a ticket in `waiting` when its worker reported `waiting`
/// ```
pub fn follow(before: State, after: State, incoming: Event) -> State {
  // Most events touch no ticket, and a ledger from before the rule keeps none.
  use <- bool.guard(
    when: after.news == None || before.tickets == after.tickets,
    return: after,
  )

  // In the order the tickets were opened, so that a replay finds the same news
  // in the same order.
  state.tickets_oldest_first(after)
  |> list.fold(after, fn(acc, ticket) {
    let was = dict.get(before.tickets, ticket.id)

    // Only a ticket the event changed can be news.
    case was == Ok(ticket) {
      True -> acc
      False ->
        acc
        |> spoken_to(ticket)
        |> noticed(ticket, result.map(was, rest_of), incoming)
    }
  })
}

/// The tickets a wake would name at `now`, or none when no wake may go out.
/// `unsettled` are those whose work the host has still to read or check, which
/// have not come to rest yet however they look.
///
/// ## Examples
///
/// ```gleam
/// // -> [] while the router has a turn under way
/// ```
pub fn due(
  current: State,
  now: Int,
  unsettled: List(TicketId),
) -> List(TicketId) {
  // A wake is a turn of the router's, so it takes an idle one and a project that
  // may still spend.
  case current.news, current.router, current.ceiling {
    Some(news), state.RouterIdle, model.CeilingClear -> {
      let recent = within_hour(news.told_ms, now)
      let close = list.any(recent, fn(at) { now - at < min_gap_ms })

      // A wake that is too soon is only late: the news stays.
      case close || list.length(recent) >= max_wakes {
        True -> []
        False ->
          news.waiting
          |> list.filter(fn(id) { !list.contains(unsettled, id) })
          |> list.take(max_named)
      }
    }
    _, _, _ -> []
  }
}

/// The host wakes the router with these tickets, which `due` named.
///
/// ## Examples
///
/// ```gleam
/// // -> Error(NothingToTell) for a ticket that is no news
/// ```
pub fn tell(current: State, now: Int, tickets: List(TicketId)) -> Step {
  let allowed = due(current, now, [])
  let known =
    tickets != []
    && list.length(tickets) <= max_named
    && list.all(tickets, is_waiting(current, _))

  // The engine asks `due` again because the ledger replays through here, and a
  // wake that breaks a bound must not be in it.
  case current.news, allowed, known {
    Some(news), [_, ..], True -> {
      let counted =
        list.fold(tickets, current, fn(acc, id) {
          case dict.get(acc.tickets, id) {
            Ok(ticket) ->
              state.put_ticket(acc, Ticket(..ticket, told: ticket.told + 1))
            Error(Nil) -> acc
          }
        })
      let told =
        News(
          ..news,
          waiting: list.filter(news.waiting, fn(id) {
            !list.contains(tickets, id)
          }),
          telling: tickets,
          reported: [],
          told_ms: [now, ..within_hour(news.told_ms, now)],
        )
      Ok(
        #(State(..counted, news: Some(told), router: state.RouterBusy), [
          event.TellRouter(tickets),
        ]),
      )
    }
    _, _, _ -> Error(event.NothingToTell)
  }
}

/// The router's turn ended, so nothing is in front of it.
///
/// ## Examples
///
/// ```gleam
/// // -> a state whose `news.telling` and `news.reported` are empty
/// ```
pub fn heard(current: State) -> State {
  let news =
    option.map(current.news, fn(news) {
      News(..news, telling: [], reported: [])
    })
  State(..current, news:)
}

/// The router writes to the owner. A question stands until the owner posts, or
/// until the router asks another.
///
/// ## Examples
///
/// ```gleam
/// // -> Error(SaidEnough) for the thirteenth message in an hour
/// ```
pub fn say(current: State, note: event.Note, intent: Intent) -> Step {
  use news <- result.try(option.to_result(current.news, event.SaidEnough))
  let recent = within_hour(news.said_ms, note.at_ms)
  use <- bool.guard(
    when: list.length(recent) >= max_said,
    return: Error(event.SaidEnough),
  )

  // An update leaves an open question open: the owner has not answered it.
  let asking = case intent {
    event.Tells -> news.asking
    event.Asks -> Some(note.id)
  }

  let said = News(..news, said_ms: [note.at_ms, ..recent], asking:)
  Ok(#(State(..current, news: Some(said)), []))
}

/// The state after a trigger arrived. A post of the owner's answers the router's
/// question, whatever it says: the router reads it next, with its own question
/// still in front of it.
///
/// ## Examples
///
/// ```gleam
/// // -> a state whose `news.asking` is `None` for a post of the owner's
/// ```
pub fn answered(current: State, trigger: model.Trigger) -> State {
  // A trigger that is here already was read before, and says nothing new.
  let fresh = !dict.has_key(current.triggers, trigger.id)

  // Nothing else is the owner speaking to the router.
  case current.news, fresh && model.is_post(trigger) {
    Some(news), True -> State(..current, news: Some(News(..news, asking: None)))
    _, _ -> current
  }
}

/// The question the router waits for the owner to answer.
///
/// ## Examples
///
/// ```gleam
/// // -> Some(id) after `say` with `event.Asks`
/// ```
pub fn open_question(current: State) -> Option(TriggerId) {
  option.then(current.news, fn(news) { news.asking })
}

/// The tickets the router's turn is about.
///
/// ## Examples
///
/// ```gleam
/// // -> [] for a turn that holds candidates
/// ```
pub fn telling(current: State) -> List(TicketId) {
  option.map(current.news, fn(news) { news.telling })
  |> option.unwrap([])
}

/// The messages that the router may answer with what this ticket came to: of each
/// thread, the newest that asked for the work, unless it had its answer in this
/// turn. There are none while the router's turn is not about the ticket.
///
/// Only a message whose sender may be answered at all is one (`asking.invited`).
/// One per thread is enough, since everybody in the thread reads the answer.
///
/// ## Examples
///
/// ```gleam
/// // -> [] for a ticket that the owner asked for in the project itself
/// ```
pub fn askers(current: State, ticket: TicketId) -> List(TriggerId) {
  // Most tickets at rest are not what the turn is about, and the triggers of a
  // project are many.
  use <- bool.guard(when: !list.contains(telling(current), ticket), return: [])
  let reported =
    option.map(current.news, fn(news) { news.reported }) |> option.unwrap([])

  // Newest first, so that the first of a thread is the one to keep. An answered
  // one is dropped last: the one before it has not become the newest.
  dict.values(current.triggers)
  |> list.filter(fn(stored) {
    asking.invited(stored.trigger) && asked_for(stored, ticket)
  })
  |> list.sort(fn(a, b) {
    int.compare(b.trigger.at_ms, a.trigger.at_ms)
    |> order.break_tie(string.compare(b.trigger.id.value, a.trigger.id.value))
  })
  |> list.fold([], fn(kept: List(TriggerRecord), stored) {
    case
      list.any(kept, fn(other) { other.trigger.thread == stored.trigger.thread })
    {
      True -> kept
      False -> [stored, ..kept]
    }
  })
  |> list.map(fn(stored) { stored.trigger.id })
  |> list.filter(fn(id) { !list.contains(reported, id) })
}

/// The router answers a message with what its work came to. The message stays the
/// ticket's, so a later turn about the same ticket may answer it again.
///
/// ## Examples
///
/// ```gleam
/// // -> Error(NotOffered(id)) for a second answer in the same turn
/// ```
pub fn report(current: State, trigger: TriggerId) -> Step {
  let open =
    list.any(telling(current), fn(ticket) {
      list.contains(askers(current, ticket), trigger)
    })

  // The turn remembers the answer, which is what makes it one.
  case current.news, open {
    Some(news), True -> {
      let reported = [trigger, ..news.reported]
      Ok(#(State(..current, news: Some(News(..news, reported:))), []))
    }
    _, _ -> Error(event.NotOffered(trigger))
  }
}

/// Whether the router made this message the ticket's work. One that went to the
/// worker by itself was never the router's to answer.
fn asked_for(stored: TriggerRecord, ticket: TicketId) -> Bool {
  case stored.fate {
    state.Decided(state.Accepted(ticket: id))
    | state.Decided(state.Attached(ticket: id))
    | state.Decided(state.Resumed(ticket: id)) -> id == ticket
    state.Decided(_) | state.Awaiting | state.Offered -> False
  }
}

// --- following a ticket ---------------------------------------------------------

/// A person's word starts a ticket's count of wakes again.
fn spoken_to(current: State, ticket: Ticket) -> State {
  case ticket.heard, ticket.told {
    _, 0 -> current
    model.PersonHeard, _ -> state.put_ticket(current, Ticket(..ticket, told: 0))
    model.Silent, _ | model.RouterHeard, _ -> current
  }
}

/// Adds a ticket that came to rest to the news, and takes out one that went back
/// to work or that a person or the router has just dealt with.
fn noticed(
  current: State,
  ticket: Ticket,
  was: Result(#(stage.Stage, model.Question), Nil),
  incoming: Event,
) -> State {
  let now = state.stage_of(ticket)

  // The count is read from the state, because `spoken_to` may have reset it.
  let told =
    dict.get(current.tickets, ticket.id)
    |> result.map(fn(found) { found.told })
    |> result.unwrap(0)

  // A change that leaves both alone is no news, and no reason to drop any.
  case was == Ok(rest_of(ticket)), at_rest(now) && !by_hand(incoming) {
    True, _ -> current
    False, True if told < max_per_ticket ->
      put_waiting(current, fn(waiting) {
        case list.contains(waiting, ticket.id) {
          True -> waiting
          False -> list.append(waiting, [ticket.id])
        }
      })
    False, _ -> put_waiting(current, list.filter(_, fn(id) { id != ticket.id }))
  }
}

/// Where a ticket's work stands, as far as news goes. The question is part of it,
/// because a worker that asks a second one before the first is answered is at the
/// same stage and has something new to say.
fn rest_of(ticket: Ticket) -> #(stage.Stage, model.Question) {
  #(state.stage_of(ticket), ticket.question)
}

/// Whether nothing more happens on a ticket at this stage by itself.
fn at_rest(now: stage.Stage) -> Bool {
  case now {
    stage.StageEnded(_) | stage.Idle -> True
    stage.PersonDelivery
    | stage.PersonAnswer
    | stage.PersonReview
    | stage.PersonBlocked
    | stage.PersonFailed
    | stage.PersonCheck -> True
    stage.Queued | stage.Working -> False
  }
}

/// Whether the owner or the router did this to the ticket. Both know of it.
fn by_hand(incoming: Event) -> Bool {
  case incoming {
    event.Routed(_, _)
    | event.RoutedStop(_, _)
    | event.RoutedIgnore(_, _)
    | event.RoutedAnswer(_)
    | event.RouterOpened(_, _, _, _)
    | event.RouterWrote(_, _, _)
    | event.RouterRenamed(_, _)
    | event.RouterClosed(_)
    | event.Answered(_, _, _)
    | event.PersonPublished(_, _, _)
    | event.PersonStopped(_, _)
    | event.PersonClosed(_, _)
    | event.RetryRequested(_, _)
    | event.RecheckRequested(_, _) -> True

    // What a worker, a check or the source did.
    event.TriggerArrived(_, _)
    | event.AssignmentLive(_, _)
    | event.AssignmentEnded(_, _, _)
    | event.SessionBound(_, _, _)
    | event.WorkerFailed(_, _, _)
    | event.Reported(_, _, _, _)
    | event.HeadObserved(_, _, _)
    | event.ReviewRequested(_, _, _)
    | event.PublishedUnchecked(_, _)
    | event.InputFailed(_, _)
    | event.InputDelivered(_, _)
    | event.CheckFinished(_, _)
    | event.PullRequestOpened(_, _)
    | event.Concluded(_, _) -> False

    // These are about the project, and none of them brings a ticket to rest.
    event.OwnerPostsApart
    | event.RouterHears
    | event.RouterTold(_, _)
    | event.RouterSaid(_, _)
    | event.AgentChosen(_, _)
    | event.RouterTurnEnded
    | event.Requeued(_, _)
    | event.ModeSet(_, _, _)
    | event.VerdictRecorded(_, _, _, _, _)
    | event.PolicyVersionSet(_)
    | event.RouterPinSet(_, _)
    | event.Labelled(_, _, _)
    | event.CeilingChanged(_) -> False
  }
}

/// Changes which tickets wait to be told of. A ledger that keeps no news has
/// none to change.
fn put_waiting(
  current: State,
  change: fn(List(TicketId)) -> List(TicketId),
) -> State {
  let news =
    option.map(current.news, fn(news) {
      News(..news, waiting: change(news.waiting))
    })
  State(..current, news:)
}

fn is_waiting(current: State, id: TicketId) -> Bool {
  option.map(current.news, fn(news) { list.contains(news.waiting, id) })
  |> option.unwrap(False)
}

/// The times that are in the hour before `now`. One after `now` was written
/// before the clock was set back, and would hold everything up until then.
fn within_hour(times: List(Int), now: Int) -> List(Int) {
  list.filter(times, fn(at) { at <= now && now - at < hour_ms })
}
