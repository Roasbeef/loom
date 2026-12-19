//// Tests for `client/session_insight/cycle`: whole wakes over a real session
//// store, a made-up provider and a made-up daemon (protocol-change/135,
//// sections 2, 9 and 10c, and the addendum of 2026-12-03). Every request goes
//// to a fake transport, every secret is invented here, and nothing reads the
//// environment.

import client/insight_failure
import client/session_insight/book
import client/session_insight/control
import client/session_insight/cycle
import client/session_insight/host
import client/session_insight/store
import client/session_insight/survey
import client/session_insight/switch
import gleam/bit_array
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck
import runtime/api
import session_view/insight/progress
import storage/insights
import support/insight_provider.{type Reply, Cut, Refuses, Says} as provider
import support/insight_rig as rig
import support/insight_routes as routes
import telemetry/level
import telemetry/log
import telemetry/record

/// A value no shape rule masks, so only the exact pass can remove it.
const sentinel = "plum orchard lantern 7"

const facts_reply =
  "{\"facts\":[{\"kind\":\"decision\",\"text\":\"The agent chose the made-up cache.\",\"why\":null,\"cites\":[\"r2\"],\"quote\":\"chose the made-up cache\",\"links\":[]}],\"claims\":[{\"act\":\"asked\",\"text\":\"asked for a cache\",\"message\":\"r1\",\"quote\":\"please add a made-up cache\",\"accepts\":null}]}"

const brief_reply =
  "{\"where\":[{\"text\":\"The cache is chosen.\",\"facts\":[\"f1\"]}],\"decisions\":[],\"results\":[],\"open\":[],\"changes\":[]}"

/// The time of the first wake: long after the entries, so the session is
/// quiet.
const now = 1_756_001_000_000

type Bench {
  Bench(
    rig: rig.Rig,
    script: provider.Script,
    copies: Subject(insights.Copy),
    records: Subject(record.Record),
  )
}

fn bench(replies: List(Reply)) -> Bench {
  let r = rig.open()
  rig.say(r, 1, [
    rig.Person(
      "owner-1",
      "Olive",
      "please add a made-up cache, the code is " <> sentinel,
    ),
    rig.Agent("I chose the made-up cache. " <> sentinel <> " and " <> encoded()),
  ])
  Bench(
    r,
    provider.script(replies),
    process.new_subject(),
    process.new_subject(),
  )
}

fn encoded() -> String {
  bit_array.base64_encode(bit_array.from_string(sentinel), True)
}

fn wiring(b: Bench, at: Int) -> cycle.Wiring {
  let catalogue = routes.catalogue()
  cycle.Wiring(
    session: b.rig.session,
    writer: rig.writer(b.rig),
    asks: fn() { Ok([]) },
    catalogue:,
    gateway: provider.gateway(b.script, catalogue),
    home: None,
    secrets: fn() { [sentinel, provider.key] },
    host: routes.daemon(b.copies),
    clock: fn() { at },
    pace: book.Pace(..book.default_pace, idle_ms: 0, short_part_chars: 1),
    timeout_ms: 5000,
    logger: log.new(sink: log.to_subject(b.records), threshold: level.Debug),
  )
}

fn turn_on(b: Bench) -> Nil {
  let recipient = routes.route(routes.catalogue()).recipient
  let deps =
    switch.Deps(
      session: b.rig.session,
      writer: rig.writer(b.rig),
      catalogue: routes.catalogue(),
      host: Some(routes.daemon(b.copies)),
      pressed: fn() { Nil },
    )
  assert switch.apply(deps, switch.TurnOn(recipient)) == Ok(Nil)
}

fn turn_off(b: Bench) -> Nil {
  let assert Ok(found) = store.control(b.rig.session) as "the control reads"
  let assert Ok(edits) = store.switched_off(found) as "off is built"
  let assert Ok(Nil) = store.commit(rig.writer(b.rig), edits) as "off commits"
  Nil
}

fn drain(subject: Subject(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(first) -> [first, ..drain(subject)]
    Error(Nil) -> []
  }
}

fn cells(b: Bench) -> store.Cells {
  let assert Ok(found) = store.cells(b.rig.session) as "the cells read"
  found
}

/// Wakes until a wake asks for no further one, collecting the memory.
fn settle(b: Bench, at: Int, memory: cycle.Memory, left: Int) -> cycle.Memory {
  let report = cycle.run(wiring(b, at), memory, insight_failure.Timer)
  case report.wake_at {
    Some(next) if next <= at && left > 0 ->
      settle(b, at, report.memory, left - 1)
    Some(_) | None -> report.memory
  }
}

/// Wakes at each time a wake asks for, so a failure schedule is waited out,
/// until a wake asks for none or `left` wakes have run.
fn settle_through(
  b: Bench,
  at: Int,
  memory: cycle.Memory,
  left: Int,
) -> cycle.Memory {
  let report = cycle.run(wiring(b, at), memory, insight_failure.Timer)
  case report.wake_at {
    Some(next) if left > 0 ->
      settle_through(b, int.max(next, at), report.memory, left - 1)
    Some(_) | None -> report.memory
  }
}

pub fn a_switched_on_session_is_read_briefed_and_copied_test() {
  let b = bench([Says(facts_reply), Says(brief_reply)])
  turn_on(b)
  let _ = settle(b, now, cycle.fresh(), 6)

  let assert [extraction, briefing] = provider.sent(b.script)
    as "one extraction and one brief"
  assert string.contains(extraction, "<records>")
  assert string.contains(briefing, "<facts>")

  let held = cells(b)
  assert list.length(held.facts) == 1
  assert list.length(held.claims) == 1
  assert option.is_some(held.brief)

  let copies = drain(b.copies)
  let assert Ok(last) = list.last(copies) as "a copy was sent"
  assert last.status == insights.Current
  assert string.contains(last.view, "The cache is chosen.")
  assert last.cards != ""
  assert list.length(rig.usage_rows(b.rig)) == 2

  // The secret, whole or encoded, is in nothing that left or was kept.
  let assert Ok(written) =
    api.reserved_facts(b.rig.runtime, prefix: api.insight_fact_prefix)
    as "the cells list"
  let everything =
    string.concat([
      extraction,
      briefing,
      string.inspect(written),
      string.inspect(copies),
      string.inspect(rig.usage_rows(b.rig)),
      string.inspect(drain(b.records)),
    ])
  assert !string.contains(everything, sentinel)
  assert !string.contains(everything, encoded())
  assert !string.contains(everything, provider.key)
  rig.close(b.rig)
}

pub fn nothing_is_sent_for_a_session_never_switched_on_test() {
  let b = bench([Says(facts_reply)])
  let report = cycle.run(wiring(b, now), cycle.fresh(), insight_failure.Opened)

  assert report.wake_at == None
  assert provider.sent(b.script) == []
  assert drain(b.copies) == []
  assert rig.usage_rows(b.rig) == []
  assert api.reserved_facts(b.rig.runtime, prefix: api.insight_fact_prefix)
    == Ok([])
  rig.close(b.rig)
}

pub fn nothing_is_sent_with_the_switch_off_test() {
  let b = bench([Says(facts_reply)])
  turn_on(b)
  turn_off(b)
  let _ = settle(b, now, cycle.fresh(), 3)

  assert provider.sent(b.script) == []
  assert rig.usage_rows(b.rig) == []
  assert cells(b).facts == []
  let assert [only] = drain(b.copies) as "one copy"
  assert only.status == insights.Off
  rig.close(b.rig)
}

pub fn nothing_is_sent_without_a_route_or_consent_test() {
  let b = bench([Says(facts_reply)])
  turn_on(b)
  let base = wiring(b, now)
  let unrouted = cycle.Wiring(..base, catalogue: routes.unrouted_catalogue())
  let moved = cycle.Wiring(..base, catalogue: routes.moved_catalogue())
  let arrived =
    cycle.Wiring(
      ..base,
      host: host.Host(..base.host, custody: fn() { Ok("a-later-move") }),
    )
  let cases = [
    #(unrouted, insights.NoRoute),
    #(moved, insights.Consent),
    #(arrived, insights.Consent),
  ]

  list.each(cases, fn(one) {
    let report = cycle.run(one.0, cycle.fresh(), insight_failure.Opened)
    assert report.wake_at == None
    let assert [copy] = drain(b.copies) as "the status is shown"
    assert copy.status == one.1
  })
  assert provider.sent(b.script) == []
  assert rig.usage_rows(b.rig) == []
  assert cells(b).facts == []
  rig.close(b.rig)
}

pub fn too_many_secrets_send_nothing_and_say_only_a_number_test() {
  let b = bench([Says(facts_reply)])
  turn_on(b)
  let values =
    list.repeat(Nil, 129)
    |> list.index_map(fn(_, n) { "made-up-value-" <> int.to_string(n) })
  let refused = cycle.Wiring(..wiring(b, now), secrets: fn() { values })
  let _ = cycle.run(refused, cycle.fresh(), insight_failure.Opened)

  assert provider.sent(b.script) == []
  let assert [copy] = drain(b.copies) as "a failed copy"
  assert copy.status == insights.Failed
  assert copy.view == ""
  assert !string.contains(string.inspect(drain(b.records)), "made-up-value-1")
  rig.close(b.rig)
}

pub fn a_press_between_the_decision_and_the_send_stops_the_request_test() {
  let b = bench([Says(facts_reply)])
  turn_on(b)
  let base = wiring(b, now)
  let pressing =
    cycle.Wiring(
      ..base,
      host: host.Host(..base.host, acquire: fn(_) {
        turn_off(b)
        Ok(fn() { Nil })
      }),
    )
  let _ = cycle.run(pressing, cycle.fresh(), insight_failure.Opened)

  assert provider.sent(b.script) == []
  assert rig.usage_rows(b.rig) == []
  rig.close(b.rig)
}

pub fn a_refused_request_waits_before_it_is_tried_again_test() {
  let b = bench([Refuses(503), Says(facts_reply)])
  turn_on(b)
  let failed = settle(b, now, cycle.fresh(), 3)
  assert list.length(provider.sent(b.script)) == 1

  // Within the first minute nothing more is sent; after it, one more is.
  let early = settle(b, now + 30_000, failed, 3)
  assert list.length(provider.sent(b.script)) == 1
  let assert Ok(shown) = list.last(drain(b.copies)) as "copies"
  assert shown.status == insights.Failed

  let _ = cycle.run(wiring(b, now + 61_000), early, insight_failure.Timer)
  assert list.length(provider.sent(b.script)) == 2
  assert list.length(cells(b).facts) == 1
  rig.close(b.rig)
}

pub fn two_unreadable_answers_make_the_part_a_gap_test() {
  let b = bench([Says("not json"), Says("still not json")])
  turn_on(b)
  let once = settle(b, now, cycle.fresh(), 3)
  assert gaps(b) == 0
  let twice = cycle.run(wiring(b, now + 61_000), once, insight_failure.Timer)

  // The gap does not clear the failure schedule: the next part waits.
  assert insight_failure.next_at(book.health(twice.memory.book))
    == Some(now + 61_000 + 300_000)

  assert list.length(provider.sent(b.script)) == 2
  assert gaps(b) == 1
  assert gap_reasons(b) == [Some(progress.Unreadable)]
  assert cells(b).facts == []
  rig.close(b.rig)
}

// A brief the output limit cut short is not asked for again until a newer fact
// arrives. With nothing else to read, the session says its insights could not
// be updated, not that they are current: a finished session would otherwise be
// left with no brief, so never markable, and no reason given.
pub fn a_cut_brief_is_not_shown_as_current_test() {
  let b = bench([Says(facts_reply), Cut("{\"where\":[")])
  turn_on(b)
  let _ = settle(b, now, cycle.fresh(), 8)

  let briefs =
    list.count(provider.sent(b.script), fn(body) {
      string.contains(body, "<facts>")
    })
  assert briefs == 1
  assert option.is_none(cells(b).brief)

  let assert Ok(shown) = list.last(drain(b.copies)) as "copies"
  assert shown.status == insights.Failed
  rig.close(b.rig)
}

// Try again asks for a cut brief once more, though no fact changed, and a brief
// that fits is then stored and the session is current.
pub fn try_again_asks_for_a_cut_brief_once_more_test() {
  let b = bench([Says(facts_reply), Cut("{\"where\":["), Says(brief_reply)])
  turn_on(b)
  let stalled = settle(b, now, cycle.fresh(), 8)
  assert option.is_none(cells(b).brief)

  let report = cycle.run(wiring(b, now), stalled, insight_failure.TryAgain)
  let _ = settle(b, now, report.memory, 4)

  let briefs =
    list.count(provider.sent(b.script), fn(body) {
      string.contains(body, "<facts>")
    })
  assert briefs == 2
  assert option.is_some(cells(b).brief)
  let assert Ok(shown) = list.last(drain(b.copies)) as "copies"
  assert shown.status == insights.Current
  rig.close(b.rig)
}

// The regression for a part of two records: its answer is cut off, so the next
// request carries one record, and neither is a gap.
pub fn a_cut_answer_for_two_records_is_not_a_gap_test() {
  let empty = "{\"facts\":[],\"claims\":[]}"
  let b = bench([Cut("{\"facts\":["), Says(empty), Says(empty)])
  turn_on(b)
  let _ = settle(b, now, cycle.fresh(), 8)

  assert gaps(b) == 0
  assert list.length(ends(b)) == 2
  assert extraction_requests(b.script) == 3
  rig.close(b.rig)
}

// A single record whose answer is cut off cannot be made smaller, so it is a
// gap, and the gap says the answer was cut off.
pub fn a_cut_answer_for_one_record_is_a_cut_off_gap_test() {
  let b = counted(1, fn(_body) { Cut("{\"facts\":[") })
  turn_on(b)
  let _ = settle(b, now, cycle.fresh(), 8)

  assert extraction_requests(b.script) == 1
  assert gap_reasons(b) == [Some(progress.CutOff)]
  rig.close(b.rig)
}

// A single record that is cut off is a gap, and the gap goes on the failure
// schedule: the next record is not asked about at once, but after the wait.
pub fn a_cut_off_gap_slows_the_next_request_test() {
  let b = counted(2, fn(_body) { Cut("{\"facts\":[") })
  turn_on(b)
  let slowed = settle(b, now, cycle.fresh(), 8)

  // The two records were asked about together, then the first alone.
  assert extraction_requests(b.script) == 2
  assert gaps(b) == 1
  let assert Ok(shown) = list.last(drain(b.copies)) as "copies"
  assert shown.status == insights.Failed

  // Nothing more is sent inside the wait, and the second record after it.
  let _ = settle(b, now + 30_000, slowed, 3)
  assert extraction_requests(b.script) == 2
  let _ = cycle.run(wiring(b, now + 61_000), slowed, insight_failure.Timer)
  assert extraction_requests(b.script) == 3
  assert gaps(b) == 2
  rig.close(b.rig)
}

// A cut answer about the first of two renderer parts is read in pieces that do
// not cross into the second: the cap covers the first part's records only.
pub fn a_cut_first_part_is_read_in_pieces_that_stop_at_its_end_test() {
  let said =
    list.append(
      list.index_map(list.repeat(Nil, 5), fn(_, i) {
        rig.Agent("Step zebra-" <> int.to_string(i + 1) <> " " <> filler(i))
      }),
      [
        rig.Person(
          "owner-1",
          "Olive",
          "Next, zebra-6 please do the other part.",
        ),
        rig.Agent("Step zebra-7 ran."),
        rig.Agent("Step zebra-8 ran."),
      ],
    )
  let b = session_of(said, cutting_over(2))
  turn_on(b)
  let _ = settle_through(b, now, cycle.fresh(), 300)

  // The first request held the five records of the first part and no more.
  let assert [first, ..] = provider.sent(b.script)
  assert list.length(records_of(first)) == 5

  // Some part ended at the first part's last record, so no piece crossed it.
  let assert Ok(branch) =
    survey.read(b.rig.session, cells(b), [], routes.daemon(b.copies).senders)
    as "the branch reads"
  let assert Ok(fifth) = list.drop(branch.records, 4) |> list.first
    as "a fifth record"
  assert list.contains(list.map(ends(b), fn(end) { end.seq }), fifth.seq)
  assert gaps(b) == 0
  assert furthest(b) == last_seq(b)
  rig.close(b.rig)
}

// A fake model cuts off every answer about more than `limit` records and keeps
// every other. Whatever the session's length and the limit, each record ends
// up under a kept part or a gap and under no two of them, only a part of a
// single record that is still cut off is a gap, and the number of extraction
// requests stays within twice the records.
pub fn a_cut_off_session_is_read_in_smaller_parts_test() {
  qcheck.default_config()
  |> qcheck.with_test_count(30)
  |> qcheck.with_seed(qcheck.seed(2_028_011))
  |> qcheck.run(
    qcheck.tuple2(qcheck.bounded_int(1, 14), qcheck.bounded_int(0, 15)),
    fn(drawn) {
      let #(records, limit) = drawn
      let b = counted(records, cutting_over(limit))
      turn_on(b)
      let _ = settle_through(b, now, cycle.fresh(), 300)
      let asked = extraction_requests(b.script)

      // Everything was read: another wake asks for nothing more.
      let _ = settle_through(b, now + 400 * 86_400_000, cycle.fresh(), 3)
      assert extraction_requests(b.script) == asked

      assert asked <= 2 * records
      assert covered_once(b)
      assert furthest(b) == last_seq(b)

      // A gap is only ever a single record that was cut off on its own.
      let gapped = list.length(gap_reasons(b))
      assert gapped
        == case limit {
          0 -> records
          _ -> 0
        }
      assert list.length(cells(b).facts) == list.length(ends(b))
      rig.close(b.rig)
    },
  )
}

pub fn a_rewind_off_the_stored_leaf_raises_the_lineage_test() {
  let b = bench([Says(facts_reply), Says(brief_reply)])
  turn_on(b)
  let memory = settle(b, now, cycle.fresh(), 6)
  assert lineage(b) == 0

  // Extending the branch keeps the counter; moving to the first entry's other
  // child raises it once.
  rig.say(b.rig, 10, [rig.Agent("A further made-up step.")])
  let report = cycle.run(wiring(b, now), memory, insight_failure.Timer)
  assert lineage(b) == 0
  rig.navigate(b.rig, Some(rig.entry_id(1)))
  rig.say(b.rig, 20, [rig.Agent("A different made-up path.")])
  let _ = cycle.run(wiring(b, now), report.memory, insight_failure.Timer)
  assert lineage(b) == 1
  rig.close(b.rig)
}

// A session of `records` agent messages, each carrying a token of its own, over
// a provider that answers by what each request holds.
fn counted(records: Int, answer: fn(String) -> Reply) -> Bench {
  session_of(
    list.index_map(list.repeat(Nil, records), fn(_, index) {
      rig.Agent(
        "The made-up step zebra-" <> int.to_string(index + 1) <> " ran.",
      )
    }),
    answer,
  )
}

// A session of the given messages over a provider that answers by what each
// request holds.
fn session_of(said: List(rig.Said), answer: fn(String) -> Reply) -> Bench {
  let r = rig.open()
  rig.say(r, 1, said)
  Bench(
    r,
    provider.responding(answer),
    process.new_subject(),
    process.new_subject(),
  )
}

// About 1,400 characters of words no other record repeats, so the repeat rule
// leaves them whole.
fn filler(n: Int) -> String {
  list.index_map(list.repeat(Nil, 200), fn(_, i) {
    "w" <> int.to_string(n) <> "x" <> int.to_string(i)
  })
  |> string.join(" ")
}

// The records of an extraction request: the ones written `[r1 ...]` after the
// line that opens its `<records>` section. The instructions name the section
// too, but never at the start of a line, and the body is JSON, so the line
// break is the two characters backslash and n.
fn records_of(body: String) -> List(String) {
  case string.split_once(body, "<records>\\n") {
    Error(Nil) -> []
    Ok(#(_, after)) ->
      string.split(after, "[r")
      |> list.drop(1)
      |> list.filter(fn(piece) {
        case string.first(piece) {
          Ok(grapheme) -> result_is_ok(int.parse(grapheme))
          Error(Nil) -> False
        }
      })
  }
}

fn result_is_ok(found: Result(Int, Nil)) -> Bool {
  case found {
    Ok(_) -> True
    Error(Nil) -> False
  }
}

// A fake model that cuts off any extraction answer about more than `limit`
// records, and otherwise saves one fact quoting the first record's token.
fn cutting_over(limit: Int) -> fn(String) -> Reply {
  fn(body) {
    case records_of(body) {
      [] -> Says(brief_reply)
      held ->
        case list.length(held) > limit {
          True -> Cut("{\"facts\":[")
          False -> Says(token_fact(body))
        }
    }
  }
}

fn token_fact(body: String) -> String {
  let assert Ok(#(_, after)) = string.split_once(body, "<records>\\n")
    as "an extraction request has records"
  let assert Ok(#(_, rest)) = string.split_once(after, "zebra-")
    as "a record carries its token"
  let token = "zebra-" <> leading_digits(rest)

  "{\"facts\":[{\"kind\":\"event\",\"text\":\"Step "
  <> token
  <> " ran.\",\"why\":null,\"cites\":[\"r1\"],\"quote\":\"step "
  <> token
  <> "\",\"links\":[]}],\"claims\":[]}"
}

fn leading_digits(text: String) -> String {
  case string.pop_grapheme(text) {
    Ok(#(grapheme, rest)) ->
      case int.parse(grapheme) {
        Ok(_) -> grapheme <> leading_digits(rest)
        Error(Nil) -> ""
      }
    Error(Nil) -> ""
  }
}

fn extraction_requests(script: provider.Script) -> Int {
  list.count(provider.sent(script), fn(body) { records_of(body) != [] })
}

fn ends(b: Bench) -> List(progress.End) {
  let assert Some(state) = cells(b).progress as "the state"
  state.value.ends
}

fn gap_reasons(b: Bench) -> List(option.Option(progress.GapReason)) {
  let assert Some(state) = cells(b).progress as "the state"
  list.map(state.value.gaps, fn(gap) { gap.reason })
}

// Whether no record is covered twice: the parts end at distinct sequences, in
// the order they were stored, and no gap starts at or before the end of the
// part stored before it.
fn covered_once(b: Bench) -> Bool {
  let assert Some(state) = cells(b).progress as "the state"
  let ends = list.map(state.value.ends, fn(end) { end.seq })
  let gaps = state.value.gaps
  let ordered = list.sort(ends, int.compare)

  // A gap is one record, and no part ends inside it.
  ordered == ends
  && list.unique(ends) == ends
  && list.all(gaps, fn(gap) {
    gap.from_seq == gap.to_seq && !list.contains(ends, gap.to_seq)
  })
}

// The sequence of the last record of the session's branch.
fn last_seq(b: Bench) -> Int {
  let assert Ok(branch) =
    survey.read(b.rig.session, cells(b), [], routes.daemon(b.copies).senders)
    as "the branch reads"
  let assert Ok(last) = list.last(branch.records) as "the branch has records"

  last.seq
}

// The largest sequence a kept part or a gap reaches.
fn furthest(b: Bench) -> Int {
  let assert Some(state) = cells(b).progress as "the state"

  list.fold(
    list.append(
      list.map(state.value.ends, fn(end) { end.seq }),
      list.map(state.value.gaps, fn(gap) { gap.to_seq }),
    ),
    0,
    int.max,
  )
}

fn gaps(b: Bench) -> Int {
  let assert Some(state) = cells(b).progress as "the state"
  list.length(state.value.gaps)
}

fn lineage(b: Bench) -> Int {
  let assert Some(at) = cells(b).control as "the control"
  let cell: control.Control = at.value
  cell.lineage
}

pub fn a_session_switched_off_is_not_read_and_keeps_its_cards_test() {
  let b = bench([Says(facts_reply), Says(brief_reply)])
  turn_on(b)
  let memory = settle(b, now, cycle.fresh(), 6)
  let assert Ok(last) = list.last(drain(b.copies)) as "a full copy"
  turn_off(b)
  let asked = process.new_subject()
  let base = wiring(b, now)
  let watched =
    cycle.Wiring(
      ..base,
      asks: fn() {
        process.send(asked, "asks")
        Ok([])
      },
      secrets: fn() {
        process.send(asked, "secrets")
        []
      },
      host: host.Host(..base.host, senders: fn(principals) {
        process.send(asked, "senders")
        base.host.senders(principals)
      }),
    )

  // The machine that wrote the cards keeps them; one that has just started
  // says only that the session is off. Neither reads the branch.
  let _ = cycle.run(watched, memory, insight_failure.TryAgain)
  let assert [kept] = drain(b.copies) as "one copy"
  assert kept.status == insights.Off
  assert kept.view == last.view
  let _ = cycle.run(watched, cycle.fresh(), insight_failure.Opened)
  let assert [bare] = drain(b.copies) as "one copy"
  assert bare.status == insights.Off
  assert bare.view == ""
  assert drain(asked) == []
  rig.close(b.rig)
}

pub fn a_session_naming_too_many_senders_is_not_read_or_sent_test() {
  let r = rig.open()
  rig.say(
    r,
    1,
    list.repeat(Nil, host.senders_most + 1)
      |> list.index_map(fn(_, n) {
        rig.Person("p-" <> int.to_string(n), "P", "a made-up line")
      }),
  )
  let b =
    Bench(
      r,
      provider.script([Says(facts_reply)]),
      process.new_subject(),
      process.new_subject(),
    )
  turn_on(b)
  let asked = process.new_subject()
  let base = wiring(b, now)
  let watched =
    cycle.Wiring(
      ..base,
      host: host.Host(..base.host, senders: fn(principals) {
        process.send(asked, list.length(principals))
        base.host.senders(principals)
      }),
    )
  let report = cycle.run(watched, cycle.fresh(), insight_failure.Opened)

  assert report.wake_at == None
  assert drain(asked) == []
  assert provider.sent(b.script) == []
  let assert [copy] = drain(b.copies) as "a failed copy"
  assert copy.status == insights.Failed
  rig.close(b.rig)
}
