//// The Insights host: worked cases for each way a save ends, and a model test
//// that every save is answered exactly once under any order of press, reply,
//// late reply, timeout, new rows and a change of generation or lineage.
////
//// ## What the model checks
////
//// The system under test is the host plus a ledger of what the caller was
//// told: how many saves were sent and how many answers came back, for each
//// card. The model is written apart from the host and says which cards have a
//// save, the epoch each was pressed in, its deadline, the epoch the page's
//// rows have now and the clock. After every command the test compares the
//// host's effects with what the model expects, and checks four promises, each
//// with its own `Violation` tag so shrinking keeps a failure to the promise it
//// started with.
////
//// - `host.effects`: the effects are exactly what the model says. In
////   particular a reply with no save, a repeated reply and a press on a card
////   that already has a save give no answer.
//// - `host.once`: for every card, answers never exceed sends, and the two differ
////   by one exactly while the card has a save.
//// - `host.state`: an event that ends nothing leaves the host equal to what it
////   was.
//// - `host.drained`: when time passes every deadline, no save remains and every
////   send has its one answer.

import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import insights_fixture as fixture
import qcheck
import statem.{type Spec, type Violation, Admit, Spec, Violation}
import web_view/insights_feed as feed
import web_view/insights_host as host
import web_view/insights_rule as rule
import web_view/view/insights_view as insights

// --- worked cases ------------------------------------------------------------

const key = rule.CardKey("s-one", "f1")

fn change(view: String) -> insights.MarkChange {
  insights.MarkChange(
    session: "s-one",
    card: "f1",
    view:,
    mark: Some(feed.Useful),
  )
}

fn pressed_at(now: Int) -> host.Host {
  let #(next, _) =
    host.update(host.new(), host.Pressed(change("1.0.1.aa"), now))
  next
}

pub fn the_epoch_is_the_generation_and_the_lineage_only_test() {
  assert host.epoch_of("3.5.12.ab01") == Ok(host.Epoch("3", "5"))
  assert host.epoch_of("3.5.99.ff") == Ok(host.Epoch("3", "5"))
  assert host.epoch_of("3.5.12") == Error(Nil)
  assert host.epoch_of("3..12.ab") == Error(Nil)
  assert host.epoch_of("") == Error(Nil)
}

pub fn a_press_sends_once_and_a_second_press_changes_nothing_test() {
  let #(first, effects) =
    host.update(host.new(), host.Pressed(change("1.0.1.aa"), 100))
  assert effects == [host.Send(change("1.0.1.aa"))]
  assert host.pending(first) == 1
  assert host.next_deadline(first) == Some(100 + host.save_timeout_ms)

  let #(second, again) =
    host.update(first, host.Pressed(change("1.0.1.aa"), 200))
  assert again == []
  assert second == first
}

pub fn a_press_with_an_unreadable_view_is_answered_at_once_test() {
  let #(next, effects) =
    host.update(host.new(), host.Pressed(change("not a token"), 0))
  assert effects == [host.Answered(key, host.Refusal)]
  assert host.pending(next) == 0
}

pub fn a_stored_reply_answers_once_and_a_second_reply_only_rereads_test() {
  let stored = host.Replied(key, host.Stored(Some(feed.Mark(1, 1, 5))))
  let #(done, effects) = host.update(pressed_at(0), stored)
  assert effects == [host.Answered(key, host.Kept(Some(feed.Mark(1, 1, 5))))]
  assert host.pending(done) == 0

  let #(same, late) = host.update(done, stored)
  assert late == [host.Reread("s-one")]
  assert same == done
}

pub fn a_refused_reply_is_a_failure_test() {
  let #(_, effects) =
    host.update(pressed_at(0), host.Replied(key, host.Refused))
  assert effects == [host.Answered(key, host.Refusal)]
  assert host.view_answer(host.Refusal) == insights.Failed
}

pub fn a_tick_before_the_deadline_changes_nothing_and_one_at_it_times_out_test() {
  let start = pressed_at(1000)
  let deadline = 1000 + host.save_timeout_ms
  let #(early, none) = host.update(start, host.Ticked(deadline - 1))
  assert none == []
  assert early == start

  let #(done, effects) = host.update(start, host.Ticked(deadline))
  assert effects == [host.Answered(key, host.TimedOut)]
  assert host.pending(done) == 0

  let #(_, late) = host.update(done, host.Replied(key, host.Stored(None)))
  assert late == [host.Reread("s-one")]
}

pub fn a_new_generation_or_lineage_drops_the_save_without_a_failure_test() {
  let start = pressed_at(0)
  let #(_, generation) = host.update(start, host.Rows([#("s-one", "2.0.1.aa")]))
  assert generation == [host.Answered(key, host.Dropped)]

  let #(_, lineage) = host.update(start, host.Rows([#("s-one", "1.1.1.aa")]))
  assert lineage == [host.Answered(key, host.Dropped)]

  let #(_, damaged) = host.update(start, host.Rows([#("s-one", "")]))
  assert damaged == [host.Answered(key, host.Dropped)]
  assert host.view_answer(host.Dropped) == insights.Saved
}

pub fn a_new_revision_or_another_session_keeps_the_save_test() {
  let start = pressed_at(0)
  let #(revised, none) = host.update(start, host.Rows([#("s-one", "1.0.9.bb")]))
  assert none == []
  assert revised == start

  let #(other, none) = host.update(start, host.Rows([#("s-two", "9.9.1.aa")]))
  assert none == []
  assert other == start

  let #(gone, none) = host.update(start, host.Rows([]))
  assert none == []
  assert gone == start
}

// A press through the page and the host gives the states the preview draws: a
// mark being saved, a failure and a mark that was kept.
pub fn the_host_drives_the_pages_saving_failed_and_kept_states_test() {
  let page =
    insights.Page(
      plan: rule.plan(fixture.context()),
      sources: insights.sources_by_key(fixture.sources()),
    )
  let gateway = rule.CardKey("s-gateway", "f60")
  let start = insights.start(insights.NowOff, 1_795_530_000_000)
  let #(saving, event) =
    insights.update(page, start, insights.CardMarked(gateway, feed.Useful))
  let assert Some(insights.CardMarkChanged(sent)) = event
    as "a press on an open gateway card sends one event"
  assert dict.has_key(saving.marks, gateway)

  let #(held, effects) = host.update(host.new(), host.Pressed(sent, 0))
  assert effects == [host.Send(sent)]

  let #(_, failed_effects) =
    host.update(held, host.Replied(gateway, host.Refused))
  let assert [host.Answered(_, outcome)] = failed_effects
    as "a refusal is one answer"
  let #(failed, _) =
    insights.update(
      page,
      saving,
      insights.SaveAnswered(gateway, host.view_answer(outcome)),
    )
  assert !dict.has_key(failed.marks, gateway)

  let #(_, dropped_effects) =
    host.update(held, host.Rows([#("s-gateway", "9.9.1.aa")]))
  let assert [host.Answered(_, dropped)] = dropped_effects
    as "a change of generation is one answer"
  let #(kept, _) =
    insights.update(
      page,
      saving,
      insights.SaveAnswered(gateway, host.view_answer(dropped)),
    )
  assert !dict.has_key(kept.marks, gateway)
  assert kept.failed == start.failed
}

// --- the model ---------------------------------------------------------------

/// Fixed so a red gate is the same red gate on every machine.
const seed = 20_261_201

const test_count = 200

const max_commands = 40

/// Three cards in one session.
const cards = 3

/// The longest the clock moves in one command, so a deadline is sometimes
/// passed in one step and sometimes in several.
const longest_step = 6000

type Model {
  Model(
    now: Int,
    /// The epoch of the rows the page holds, as generation, lineage and
    /// revision.
    rows: #(Int, Int, Int),
    /// The cards with a save, each with its epoch and deadline.
    saves: Dict(Int, #(#(Int, Int), Int)),
  )
}

/// How a `Rows` event changes the page's rows.
type Change {
  Revision
  Generation
  Lineage
  Damaged
}

/// What the daemon says in a reply.
type Verdict {
  Keeps
  Refuses
}

type Cmd {
  Press(card: Int)
  Reply(card: Int, verdict: Verdict)
  Step(ms: Int)
  Move(Change)
}

type Sut {
  Sut(host: host.Host, sent: Dict(Int, Int), answered: Dict(Int, Int))
}

fn view_of(rows: #(Int, Int, Int)) -> String {
  int.to_string(rows.0)
  <> "."
  <> int.to_string(rows.1)
  <> "."
  <> int.to_string(rows.2)
  <> ".nonce"
}

fn key_of(card: Int) -> rule.CardKey {
  rule.CardKey("s-one", "f" <> int.to_string(card))
}

fn count(counts: Dict(Int, Int), card: Int) -> Int {
  result.unwrap(dict.get(counts, card), 0)
}

fn bump(counts: Dict(Int, Int), card: Int) -> Dict(Int, Int) {
  dict.insert(counts, card, count(counts, card) + 1)
}

fn next_model(model: Model, cmd: Cmd) -> Model {
  case cmd {
    Press(card) ->
      case dict.has_key(model.saves, card) {
        True -> model
        False ->
          Model(
            ..model,
            saves: dict.insert(model.saves, card, #(
              #(model.rows.0, model.rows.1),
              model.now + host.save_timeout_ms,
            )),
          )
      }

    Reply(card, _) -> Model(..model, saves: dict.delete(model.saves, card))

    Step(ms) -> {
      let now = model.now + ms
      Model(
        ..model,
        now:,
        saves: dict.filter(model.saves, fn(_, save) { save.1 > now }),
      )
    }

    Move(change) -> {
      let rows = case change {
        Revision -> #(model.rows.0, model.rows.1, model.rows.2 + 1)
        Generation -> #(model.rows.0 + 1, model.rows.1, model.rows.2)
        Lineage -> #(model.rows.0, model.rows.1 + 1, model.rows.2)
        Damaged -> model.rows
      }
      let still = fn(_, save: #(#(Int, Int), Int)) {
        change == Revision || save.0 == #(rows.0, rows.1) && change != Damaged
      }
      Model(..model, rows:, saves: dict.filter(model.saves, still))
    }
  }
}

fn event_of(model: Model, cmd: Cmd) -> host.Event {
  case cmd {
    Press(card) ->
      host.Pressed(
        insights.MarkChange(
          session: "s-one",
          card: "f" <> int.to_string(card),
          view: view_of(model.rows),
          mark: Some(feed.Noise),
        ),
        model.now,
      )

    Reply(card, Keeps) ->
      host.Replied(key_of(card), host.Stored(Some(feed.Mark(1, 1, card))))

    Reply(card, Refuses) -> host.Replied(key_of(card), host.Refused)
    Step(ms) -> host.Ticked(model.now + ms)

    Move(change) -> {
      let rows = case change {
        Revision -> #(model.rows.0, model.rows.1, model.rows.2 + 1)
        Generation -> #(model.rows.0 + 1, model.rows.1, model.rows.2)
        Lineage -> #(model.rows.0, model.rows.1 + 1, model.rows.2)
        Damaged -> model.rows
      }
      case change {
        Damaged -> host.Rows([#("s-one", "damaged")])
        Revision | Generation | Lineage ->
          host.Rows([#("s-one", view_of(rows))])
      }
    }
  }
}

/// The effects the model expects, by card in key order, as the outcome each
/// ended save has.
fn expected(model: Model, cmd: Cmd) -> List(host.Effect) {
  let after = next_model(model, cmd)
  let ended = fn(outcome: fn(Int) -> host.Outcome) {
    dict.keys(model.saves)
    |> list.filter(fn(card) { !dict.has_key(after.saves, card) })
    |> list.sort(fn(a, b) { string.compare(key_of(a).card, key_of(b).card) })
    |> list.map(fn(card) { host.Answered(key_of(card), outcome(card)) })
  }

  case cmd {
    Press(card) ->
      case dict.has_key(model.saves, card) {
        True -> []
        False -> [host.Send(sent_change(model, card))]
      }

    Reply(card, verdict) ->
      case dict.has_key(model.saves, card), verdict {
        False, _ -> [host.Reread("s-one")]
        True, Keeps -> [
          host.Answered(key_of(card), host.Kept(Some(feed.Mark(1, 1, card)))),
        ]
        True, Refuses -> [host.Answered(key_of(card), host.Refusal)]
      }

    Step(_) -> ended(fn(_) { host.TimedOut })
    Move(_) -> ended(fn(_) { host.Dropped })
  }
}

fn sent_change(model: Model, card: Int) -> insights.MarkChange {
  insights.MarkChange(
    session: "s-one",
    card: "f" <> int.to_string(card),
    view: view_of(model.rows),
    mark: Some(feed.Noise),
  )
}

fn execute(sut: Sut, model: Model, cmd: Cmd) -> Result(Sut, Violation) {
  let before = sut.host
  let #(next, effects) = host.update(before, event_of(model, cmd))
  let want = expected(model, cmd)

  case effects == want {
    False ->
      Error(Violation(
        tag: "host.effects",
        detail: "expected "
          <> string.inspect(want)
          <> ", got "
          <> string.inspect(effects),
      ))
    True -> {
      let sut = tally(Sut(..sut, host: next), effects)
      let after = next_model(model, cmd)
      use _ <- result.try(once(sut, after))
      stays(before, next, effects)
      |> result.map(fn(_) { sut })
    }
  }
}

// Every effect is counted for the card it names, so the ledger is what a
// caller would have been told.
fn tally(sut: Sut, effects: List(host.Effect)) -> Sut {
  list.fold(effects, sut, fn(sut, effect) {
    case effect {
      host.Send(sent) -> Sut(..sut, sent: bump(sut.sent, number(sent.card)))
      host.Answered(key, _) ->
        Sut(..sut, answered: bump(sut.answered, number(key.card)))
      host.Reread(_) -> sut
    }
  })
}

fn number(card: String) -> Int {
  string.drop_start(card, 1) |> int.parse |> result.unwrap(-1)
}

// An answer count is never above the send count, and the two differ by one
// exactly while the model says the card has a save.
fn once(sut: Sut, model: Model) -> Result(Nil, Violation) {
  let broken =
    list.filter(counting(1, cards), fn(card) {
      let open = case dict.has_key(model.saves, card) {
        True -> 1
        False -> 0
      }
      count(sut.sent, card) - count(sut.answered, card) != open
    })

  case broken, host.pending(sut.host) == dict.size(model.saves) {
    [], True -> Ok(Nil)
    _, _ ->
      Error(Violation(
        tag: "host.once",
        detail: "cards "
          <> string.inspect(broken)
          <> " sent "
          <> string.inspect(sut.sent)
          <> " answered "
          <> string.inspect(sut.answered)
          <> " pending "
          <> int.to_string(host.pending(sut.host)),
      ))
  }
}

// An event that gave no effect, or only a reread, leaves the host as it was.
fn stays(
  before: host.Host,
  after: host.Host,
  effects: List(host.Effect),
) -> Result(Nil, Violation) {
  let quiet =
    list.all(effects, fn(effect) {
      case effect {
        host.Reread(_) -> True
        host.Send(_) | host.Answered(..) -> False
      }
    })

  case quiet && before != after {
    True ->
      Error(Violation(
        tag: "host.state",
        detail: "an event that answered nothing moved the host",
      ))
    False -> Ok(Nil)
  }
}

fn finish(sut: Sut, model: Model) -> Result(Nil, Violation) {
  let #(drained, effects) =
    host.update(sut.host, host.Ticked(model.now + 100 * longest_step))
  let sut = tally(Sut(..sut, host: drained), effects)
  let unanswered =
    list.filter(counting(1, cards), fn(card) {
      count(sut.sent, card) != count(sut.answered, card)
    })

  case host.pending(drained), unanswered, host.next_deadline(drained) {
    0, [], None -> Ok(Nil)
    _, _, _ ->
      Error(Violation(
        tag: "host.drained",
        detail: "unanswered " <> string.inspect(unanswered),
      ))
  }
}

fn counting(from: Int, to: Int) -> List(Int) {
  case to < from {
    True -> []
    False -> [from, ..counting(from + 1, to)]
  }
}

fn command(_: Model) -> qcheck.Generator(Cmd) {
  let card = qcheck.bounded_int(from: 1, to: cards)

  qcheck.from_weighted_generators(#(5, qcheck.map(card, Press)), [
    #(3, qcheck.map2(card, verdict(), Reply)),
    #(3, qcheck.map(qcheck.bounded_int(from: 0, to: longest_step), Step)),
    #(1, qcheck.return(Move(Revision))),
    #(1, qcheck.return(Move(Generation))),
    #(1, qcheck.return(Move(Lineage))),
    #(1, qcheck.return(Move(Damaged))),
  ])
}

fn verdict() -> qcheck.Generator(Verdict) {
  qcheck.from_generators(qcheck.return(Keeps), [qcheck.return(Refuses)])
}

fn spec() -> Spec(Model, Cmd, Sut) {
  Spec(
    initial: Model(now: 0, rows: #(1, 0, 1), saves: dict.new()),
    command:,
    precondition: fn(_, _) { Admit },
    next_model:,
    new_sut: fn() { Sut(host.new(), dict.new(), dict.new()) },
    execute:,
    finish:,
    teardown: fn(_) { Nil },
  )
}

fn config() -> statem.Config {
  statem.default_config(seed:)
  |> statem.with_test_count(test_count)
  |> statem.with_max_commands(max_commands)
}

pub fn every_save_is_answered_exactly_once_under_any_order_test() {
  case statem.check(spec(), config()) {
    Ok(Nil) -> Nil
    Error(failure) -> panic as statem.report(failure, string.inspect)
  }
}

// A property over a generator that never reaches the states it is about proves
// nothing, so this walks the same sequences and asks that they reach each way
// a save ends, a late reply and a press on a card that has a save.
pub fn the_generated_sequences_reach_every_way_a_save_ends_test() {
  let runs = counting(0, 39)
  let walks =
    list.flat_map(runs, fn(run) {
      let commands = statem.commands(spec(), config(), run)
      walk(commands, spec().initial, [])
    })
  assert list.contains(walks, "kept")
  assert list.contains(walks, "refused")
  assert list.contains(walks, "timed_out")
  assert list.contains(walks, "dropped")
  assert list.contains(walks, "late")
  assert list.contains(walks, "second_press")
}

// The kinds of ending the model expects for each command of one sequence.
fn walk(commands: List(Cmd), model: Model, seen: List(String)) -> List(String) {
  case commands {
    [] -> seen
    [cmd, ..rest] -> {
      let kinds =
        list.filter_map(expected(model, cmd), fn(effect) {
          case effect {
            host.Answered(_, host.Kept(_)) -> Ok("kept")
            host.Answered(_, host.Refusal) -> Ok("refused")
            host.Answered(_, host.TimedOut) -> Ok("timed_out")
            host.Answered(_, host.Dropped) -> Ok("dropped")
            host.Reread(_) -> Ok("late")
            host.Send(_) -> Error(Nil)
          }
        })
      let second = case cmd {
        Press(card) ->
          case dict.has_key(model.saves, card) {
            True -> ["second_press"]
            False -> []
          }
        Reply(..) | Step(_) | Move(_) -> []
      }
      walk(
        rest,
        next_model(model, cmd),
        list.append(seen, list.append(kinds, second)),
      )
    }
  }
}
