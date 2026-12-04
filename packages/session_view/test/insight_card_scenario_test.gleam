//// The 18 items of the owner's design brief (`insight-feed/brief.md`), built as
//// stored inputs and checked card by card against the rules of note 4.7. Where
//// the note's rules give a different answer from the chosen mockup, the
//// expectation here is the note's, and a comment says so.
////
//// Alice last caught up on Monday at 18:00 and it is Tuesday 14:20. Each
//// session has its own store, so its sequences are its own. Times are Unix
//// milliseconds from a fixed Monday midnight.

import gleam/list
import gleam/option.{None, Some}
import gleam/string
import session_view/insight/brief
import session_view/insight/card
import session_view/insight/fact
import session_view/insight/fit
import session_view/insight/input
import session_view/insight/mark
import session_view/insight/open_now
import session_view/insight/state

const monday = 1_796_000_000_000

const alice = "principal-alice"

/// Alice as the reader.
fn reader() -> input.Principal {
  let assert Ok(one) = input.principal(alice) as "Alice's id is not empty"

  one
}

/// All of a session's cards delivered, as a reply with room to spare.
fn delivered(built: card.Built) -> open_now.OpenNow {
  open_now.of_fitted(fit.fit(
    built.cards,
    fit.Measure(string.byte_size, fn(_) { 10 }),
    fit.Limits(1_000_000, 1_000_000),
  ))
}

/// A time on Monday (day 0) or Tuesday (day 1).
fn time(day: Int, hour: Int, minute: Int) -> Int {
  monday + day * 86_400_000 + hour * 3_600_000 + minute * 60_000
}

fn place(seq: Int, day: Int, hour: Int, minute: Int) -> input.Position {
  input.Position(seq, time(day, hour, minute))
}

fn model_line(
  section: brief.Section,
  index: Int,
  text: String,
  cites: List(input.Cite),
  at: input.Position,
) -> input.Line {
  input.Line(section, index, text, cites, at, input.Current, 0)
}

fn alice_said(
  n: Int,
  act: fact.Act,
  text: String,
  quote: String,
  at: input.Position,
) -> input.Said {
  input.Said(
    fact.Claim(
      n:,
      act:,
      text:,
      principal: alice,
      name: "Alice",
      message: "m" <> text,
      quote:,
      accepts: None,
      at: at.at,
    ),
    at,
  )
}

fn session(
  lines: List(input.Line),
  rows: List(input.Row),
  claims: List(input.Said),
  gaps: List(input.Gap),
  harness: state.Counts,
) -> input.Input {
  input.Input(
    brief: Some(input.Written(1, 1, None, lines)),
    rows:,
    claims:,
    answers: [],
    gaps:,
    harness:,
    newer: [],
  )
}

/// What a card shows of itself, in the order it is drawn: the group, the kind
/// word, the key and whether it is new.
fn shown(built: card.Built) -> List(#(String, String, String, card.Age)) {
  list.map(built.cards, fn(one) {
    let age = case one {
      card.Dated(age:, ..) -> age
      card.Tally(..) -> card.Unmarked
    }

    #(
      card.group_title(card.group(one)),
      card.kind_words(card.kind(one)),
      card.ref_key(card.ref(one)),
      age,
    )
  })
}

fn gateway_retries() -> card.Built {
  let milestone = [input.Cite(fact.Milestone, input.NotOpen)]
  let caveat = [input.Cite(fact.Caveat, input.StillOpen)]
  let one =
    session(
      [
        // Item 1: the agent kept the raw labels. Monday 11:42.
        model_line(
          brief.Decisions,
          1,
          "Keep the raw error labels and add a namespaced label.",
          [input.Cite(fact.Decision, input.NotOpen)],
          place(100, 0, 11, 42),
        ),
        // Item 3: the reviewer's correction. Tuesday 09:31.
        model_line(
          brief.Changes,
          1,
          "The reviewer first reported no race, then confirmed one.",
          [input.Cite(fact.Event, input.NotOpen)],
          place(200, 1, 9, 31),
        ),
        // Item 4: pull request #2041. Tuesday 10:02.
        model_line(
          brief.Results,
          1,
          "PR #2041 is open. 391 provider tests passed at 92e4df8, before the rebase.",
          milestone,
          place(210, 1, 10, 2),
        ),
        // Items 5 and 6: two caveats under "Open or untested".
        model_line(
          brief.Open,
          1,
          "The retry path has only a scripted test.",
          caveat,
          place(230, 1, 11, 15),
        ),
        model_line(
          brief.Open,
          2,
          "Hosted CI passed before the last rebase and has not run on the current head.",
          caveat,
          place(250, 1, 12, 58),
        ),
      ],
      [],
      [
        // Item 2: Monday 16:10, before the mark.
        alice_said(
          1,
          fact.Asked,
          "Asked the agent to fix the retry bug from start to finish.",
          "ok yeah let's fix this, taking it all the way",
          place(130, 0, 16, 10),
        ),
        // Item 7: Tuesday 13:30. The "Check this" mark of slice 4 is not part
        // of a card yet.
        alice_said(
          2,
          fact.Limited,
          "Limited the change to the gateway.",
          "do 1 and 2",
          place(260, 1, 13, 30),
        ),
      ],
      [],
      state.Counts(0, 0),
    )

  card.build(one, reader(), mark.Marked(mark.Mark(150, 0)))
}

// gateway-retries: five cards are new, and the two open caveats are in the
// results group after the result, never settled. The claims are in their own
// group, newest first, after the agent's choice and the correction.
pub fn gateway_retries_cards_test() {
  let built = gateway_retries()

  assert shown(built)
    == [
      #("Results and caveats", "Milestone", "b1.r1", card.New),
      #("Results and caveats", "Caveat", "b1.o1", card.New),
      #("Results and caveats", "Caveat", "b1.o2", card.New),
      #("The agent's choices", "Decision by the agent", "b1.d1", card.Before),
      #("Corrections and changes", "Event", "b1.c1", card.New),
      #("From your messages", "Limited", "c2", card.New),
      #("From your messages", "Asked", "c1", card.Before),
    ]
  assert built.counts == card.Counts(card.NewCards(5), 2, 0, 0, 0, 0)
}

// Item 8, the open ask, is one of Loom's own records. It is no card, and the
// strip has a place for the app to put it.
pub fn gateway_retries_open_now_test() {
  let strip = delivered(gateway_retries())

  assert list.map(strip.problems.shown, fn(line) { card.ref_key(line.ref) })
    == ["b1.o2", "b1.o1"]
  assert strip.problems.total == 2
  assert strip.waiting == open_now.Listing([], 0, 0)
}

fn btc_review() -> card.Built {
  let one =
    session(
      [
        // Item 9: Monday 15:05, a narrowed finding.
        model_line(
          brief.Changes,
          1,
          "The early finding on #2624 was narrowed.",
          [input.Cite(fact.Event, input.NotOpen)],
          place(20, 0, 15, 5),
        ),
        // Item 11: the agent's choice, with no reason saved.
        model_line(
          brief.Decisions,
          1,
          "Request changes on #2624, approve six others, comment on three.",
          [input.Cite(fact.Decision, input.NotOpen)],
          place(70, 1, 12, 4),
        ),
        // Item 12: all ten reviews posted.
        model_line(
          brief.Results,
          1,
          "All 10 reviews posted and read back. Nothing was merged.",
          [input.Cite(fact.Milestone, input.NotOpen)],
          place(80, 1, 12, 12),
        ),
        // Item 13: live scenarios not tested.
        model_line(
          brief.Open,
          1,
          "#2557 and #2534 were approved, but their live scenarios were not tested.",
          [input.Cite(fact.Caveat, input.StillOpen)],
          place(90, 1, 12, 20),
        ),
      ],
      [],
      [
        // Item 10: Alice asked for the reviews. It is not joined to item 11.
        alice_said(
          1,
          fact.Asked,
          "Asked the agent to post the reviews.",
          "go ahead and post the reviews with gh",
          place(60, 1, 11, 50),
        ),
      ],
      [],
      state.Counts(0, 0),
    )

  card.build(one, reader(), mark.Marked(mark.Mark(40, 0)))
}

// btc-review: four cards are new. Alice's request and the agent's choice are
// separate cards in separate groups.
pub fn btc_review_cards_test() {
  let built = btc_review()

  assert shown(built)
    == [
      #("Results and caveats", "Milestone", "b1.r1", card.New),
      #("Results and caveats", "Caveat", "b1.o1", card.New),
      #("The agent's choices", "Decision by the agent", "b1.d1", card.New),
      #("Corrections and changes", "Event", "b1.c1", card.Before),
      #("From your messages", "Asked", "c1", card.New),
    ]
  assert built.counts == card.Counts(card.NewCards(4), 1, 0, 0, 0, 0)
}

fn index_repair() -> card.Built {
  let one =
    session(
      [
        // Item 14: progress on the small store, Monday 17:20.
        model_line(
          brief.Results,
          1,
          "The repair finishes on the small store. The large store has not been tried.",
          [input.Cite(fact.Progress, input.NotOpen)],
          place(30, 0, 17, 20),
        ),
      ],
      [
        // Item 15: an open blocker whose words said what a person must approve,
        // so the check withheld them and the card keeps only the quote.
        input.Row(
          15,
          input.OpenBlocker,
          fact.Withheld(fact.ByAgent),
          "blocked pending the owner's approval for the write grant",
          input.Unsettled,
          place(80, 1, 13, 20),
          None,
        ),
      ],
      [],
      [],
      // Item 16: counted by Loom, with no time of its own.
      state.Counts(12, 3),
    )

  card.build(one, reader(), mark.Marked(mark.Mark(35, 0)))
}

// index-repair: the withheld blocker is the one new card, drawn first as "May
// be waiting on you" and labelled as the agent's own words. The counts follow
// in "Counted by Loom". The stop at 13:52 is Loom's own record and no card.
pub fn index_repair_cards_test() {
  let built = index_repair()

  assert shown(built)
    == [
      #("May be waiting on you", "May be waiting", "f15", card.New),
      #("Results and caveats", "Progress", "b1.r1", card.Before),
      #("Counted by Loom", "Counted", "h:failed", card.Unmarked),
      #("Counted by Loom", "Counted", "h:continues", card.Unmarked),
    ]
  assert built.counts == card.Counts(card.NewCards(1), 1, 1, 1, 0, 0)

  let strip = delivered(built)

  assert list.map(strip.waiting.shown, fn(line) { line.text })
    == ["blocked pending the owner's approval for the write grant"]
  assert strip.problems == open_now.Listing([], 0, 0)
}

fn docs_pass() -> card.Built {
  let one =
    session(
      [
        // Item 17: the draft threat model, Monday 14:30.
        model_line(
          brief.Results,
          1,
          "The threat model draft was finished. It is 18 pages and has not been reviewed.",
          [input.Cite(fact.Milestone, input.NotOpen)],
          place(10, 0, 14, 30),
        ),
        // Item 18: a blocker settled by a tool result on Monday 16:20. It is
        // not open, so its line is named by its section and never "Blocker".
        model_line(
          brief.Changes,
          1,
          "A failed link check was fixed and a passing result shows it.",
          [input.Cite(fact.Blocker, input.NotOpen)],
          place(25, 0, 16, 20),
        ),
      ],
      [],
      [],
      [],
      state.Counts(0, 0),
    )

  card.build(one, reader(), mark.Marked(mark.Mark(40, 0)))
}

// docs-pass: nothing is new, and the settled blocker is not called a blocker.
// The mockup's "Blocker, settled" differs from the note here.
pub fn docs_pass_cards_test() {
  let built = docs_pass()

  assert shown(built)
    == [
      #("Results and caveats", "Milestone", "b1.r1", card.Before),
      #("Corrections and changes", "Change", "b1.c1", card.Before),
    ]
  assert built.counts == card.Counts(card.NewCards(0), 0, 0, 0, 0, 0)
}

// playground has insights off, so it has no input at all. The status "off" is
// the daemon's to say, and an empty card list must not be drawn as "nothing
// happened" without it. With no brief there is no point to cover.
pub fn playground_has_no_cards_test() {
  let none =
    card.build(
      input.Input(None, [], [], [], [], state.Counts(0, 0), []),
      reader(),
      mark.NoMark,
    )

  assert none.cards == []
  assert none.covers == None
  assert none.counts.new == card.NotMarked
}

// All of the scenario's new cards: 5, 4, 1 and 0 for the four sessions, which
// is 10 new since Monday 18:00 as the mockup says.
pub fn the_scenario_has_ten_new_cards_test() {
  let total =
    [gateway_retries(), btc_review(), index_repair(), docs_pass()]
    |> list.map(fn(built) {
      case built.counts.new {
        card.NewCards(count:) -> count
        card.NotMarked -> 0
      }
    })

  assert total == [5, 4, 1, 0]
}
