//// Version 3 of the contract: what each kind of damage does to a row and a head,
//// every status and kind word, the one mark and count of a session, and the
//// people groups. Each case is stated from the contract and the sample, and the
//// generated ones loop over every row of their table.

import core/json
import gleam/list
import gleam/option.{None, Some}
import insights_fixture as fixture
import insights_json as j
import session_view/insight/card
import web_view/insights_feed
import web_view/insights_rule as rule
import web_view/session_brief

fn gateway(plan: rule.Plan) -> rule.Session {
  let assert Ok(session) =
    list.find(plan.cards, fn(session) { session.known.session == "s-gateway" })
    as "s-gateway has a card"
  session
}

fn skipped(plan: rule.Plan) -> List(#(String, String)) {
  list.map(rule.confirmation(plan).skipped, fn(skipped) {
    #(skipped.session, skipped.reason)
  })
}

fn marked(plan: rule.Plan) -> List(String) {
  list.map(rule.confirmation(plan).marks, fn(marking) { marking.session })
}

fn card_of(changes: List(#(String, json.JsonValue))) -> insights_feed.Card {
  let assert [row] =
    j.rows_of([j.row_json("s-1", "current", [j.card_json("c1", changes)], [])])
  let assert [card] = row.cards
  card
}

// --- damage, each alone on s-gateway's row -------------------------------------

fn first_card(
  fields: List(#(String, json.JsonValue)),
) -> List(#(String, json.JsonValue)) {
  let assert Ok(cards) = list.key_find(fields, "cards")
  let assert Ok(first) = list.first(fixture.items(cards))
  j.fields_of(first)
}

fn damaged_rows() -> List(
  #(
    String,
    fn(List(#(String, json.JsonValue))) -> List(#(String, json.JsonValue)),
  ),
) {
  [
    #("a card with no id", fn(fields) {
      j.with(fields, [
        #("cards", j.a([j.o(j.without(first_card(fields), "id"))])),
      ])
    }),
    #("a repeated card id", fn(fields) {
      let assert Ok(cards) = list.key_find(fields, "cards")
      let first = j.o(first_card(fields))

      j.with(fields, [
        #("cards", j.a(list.append(fixture.items(cards), [first]))),
      ])
    }),
    #("a card whose id has a space", fn(fields) {
      j.with(fields, [
        #(
          "cards",
          j.a([j.o(j.with(first_card(fields), [#("id", j.s("a b"))]))]),
        ),
      ])
    }),
    #("no cards list", fn(fields) { j.without(fields, "cards") }),
    #("no left list", fn(fields) { j.without(fields, "left") }),
    #("a left entry with open above cards", fn(fields) {
      j.with(fields, [
        #(
          "left",
          j.a([
            j.o([
              #("group", j.s("results")),
              #("by", json.Null),
              #("cards", j.i(1)),
              #("open", j.i(2)),
            ]),
          ]),
        ),
      ])
    }),
    #("mark as a string", fn(fields) {
      j.with(fields, [#("mark", j.s("later"))])
    }),
    #("mark_to with brief 0", fn(fields) {
      j.with(fields, [
        #(
          "mark_to",
          j.o([#("seq", j.i(7312)), #("brief", j.i(0)), #("at", j.i(1))]),
        ),
      ])
    }),
    #("no view", fn(fields) { j.without(fields, "view") }),
    #("an empty view", fn(fields) { j.with(fields, [#("view", j.s(""))]) }),
  ]
}

pub fn each_kind_of_damage_alone_makes_the_row_incomplete_test() {
  list.each(damaged_rows(), fn(damage) {
    let context = j.sample_with_rows(j.gateway_changed(damage.1))
    let plan = rule.plan(context)
    let session = gateway(plan)

    assert session.facts.trust == rule.Doubted
    assert list.contains(session.notes, rule.SomeUnread)
    assert rule.reason_words(rule.SomeUnread) == "Some cards could not be read"
    assert !list.contains(marked(plan), "s-gateway")
    assert list.contains(skipped(plan), #(
      "s-gateway",
      "Some cards could not be read",
    ))
    assert rule.count_words(session.facts) == "8 new"
  })
}

pub fn damage_is_named_on_the_row_test() {
  let rows =
    j.rows_of(j.gateway_changed(fn(fields) { j.without(fields, "view") }))
  let assert [row, ..] = rows

  assert row.session == "s-gateway"
  assert row.view == ""
  assert row.damage == [insights_feed.NoView]
  assert row.completeness == insights_feed.Incomplete
}

pub fn a_second_row_for_one_session_is_damage_test() {
  let rows = list.append(j.sample_rows(), [j.sample_rows() |> first_row])
  let plan = rule.plan(j.sample_with_rows(rows))
  let session = gateway(plan)

  assert session.facts.trust == rule.Doubted
  assert list.contains(session.notes, rule.SomeUnread)
  assert !list.contains(marked(plan), "s-gateway")
  assert rule.count_words(session.facts) == "8 new"
}

fn first_row(rows: List(json.JsonValue)) -> json.JsonValue {
  let assert [row, ..] = rows
  row
}

pub fn a_second_head_for_one_session_is_not_trusted_test() {
  let heads = list.append(j.sample_heads(), [first_row(j.sample_heads())])
  let plan = rule.plan(j.sample_with_heads(heads))
  let session = gateway(plan)

  assert session.facts.trust == rule.Doubted
  assert rule.count_words(session.facts) == "New count not known"
  assert session.facts.count == rule.Uncounted
  assert !list.contains(marked(plan), "s-gateway")
  assert list.contains(skipped(plan), #(
    "s-gateway",
    "Some cards could not be read",
  ))
}

pub fn a_second_head_never_says_nothing_new_test() {
  let heads = [j.head_json("s-1", []), j.head_json("s-1", [])]
  let plan = rule.plan(j.one_session(heads, []))
  let assert [session] = plan.cards
  let words = list.map(session.notes, rule.reason_words)

  assert plan.others == []
  assert list.contains(session.notes, rule.SomeUnread)
  assert list.contains(words, "Some cards could not be read")
  assert !list.contains(words, "Nothing new")
  assert rule.count_words(session.facts) == "New count not known"
  assert rule.confirmation(plan).marks == []
}

pub fn the_first_of_two_heads_is_the_one_used_test() {
  let heads = [
    j.head_json("s-1", [#("new_cards", j.i(4))]),
    j.head_json("s-1", [#("new_cards", j.i(9))]),
  ]
  let plan = rule.plan(j.one_session(heads, []))
  let assert [session] = plan.cards

  assert session.head == option.Some(session_head(heads))
  assert rule.count_words(session.facts) == "New count not known"
  assert rule.confirmation(plan).marks == []

  // A repeated head with no row has cards that are not loaded.
  let words = list.map(session.notes, rule.reason_words)

  assert list.contains(words, "Some cards could not be read")
  assert list.contains(words, "Its cards are not loaded")
}

fn session_head(heads: List(json.JsonValue)) -> insights_feed.Head {
  let assert [head, ..] = j.heads_of(heads)
  head
}

// --- counts that are not known --------------------------------------------------

pub fn a_damaged_count_is_never_zero_or_no_test() {
  let damaged = [
    #("open_rows", j.s("many")),
    #("gaps", j.s("many")),
    #("may_wait", j.s("maybe")),
    #("open_rows", json.Null),
  ]

  list.each(damaged, fn(change) {
    let heads = [j.head_json("s-1", [change])]

    // With no row, and with a complete row that holds no card.
    let bare = rule.plan(j.one_session(heads, []))
    let rowed =
      rule.plan(j.one_session(heads, [j.row_json("s-1", "current", [], [])]))

    list.each([bare, rowed], fn(plan) {
      let assert [other] = plan.others

      assert other.reason == rule.CountsUnread
      assert rule.reason_words(other.reason) == "Some counts could not be read"
    })
  })
}

pub fn a_damaged_head_count_reads_as_unknown_test() {
  let assert [head] =
    j.heads_of([
      j.head_json("s-1", [
        #("open_rows", j.s("many")),
        #("gaps", j.i(-1)),
        #("may_wait", j.s("maybe")),
        #("new_cards", j.s("many")),
      ]),
    ])

  assert head.open_rows == None
  assert head.gaps == None
  assert head.may_wait == insights_feed.WaitUnknown
  assert head.new_cards == None
}

pub fn a_damaged_new_count_with_a_mark_says_so_and_adds_nothing_test() {
  let heads = [
    j.head_json("s-1", [#("new_cards", j.s("many"))]),
    j.head_json("s-2", [#("new_cards", j.i(3))]),
  ]
  let context =
    rule.Context(
      ..j.one_session(heads, []),
      sessions: [fixture.named("s-1"), fixture.named("s-2")],
      needs: [fixture.quiet("s-1"), fixture.quiet("s-2")],
    )
  let plan = rule.plan(context)
  let assert Ok(first) =
    list.find(plan.others, fn(other) { other.known.session == "s-1" })

  assert first.reason == rule.CountUnknown
  assert rule.reason_words(first.reason) == "New count not known"
  assert plan.title == rule.NewSince(3, 900)
  assert plan.count_unknown == 1
}

pub fn a_new_card_in_a_row_gives_the_session_its_own_card_test() {
  // The head is older than its row: it counts 0 and the row holds 3 new cards.
  let heads = [j.head_json("s-1", [])]
  let fresh = fn(id) { j.card_json(id, [#("age", j.s("new"))]) }
  let rows = [
    j.row_json("s-1", "current", [fresh("a"), fresh("b"), fresh("c")], []),
  ]
  let plan = rule.plan(j.one_session(heads, rows))
  let assert [session] = plan.cards

  assert session.class == rule.HasNew
  assert session.facts.count == rule.NewCards(3)
  assert rule.count_words(session.facts) == "3 new"
  assert plan.title == rule.NewSince(3, 900)
  assert plan.others == []
}

pub fn the_larger_of_the_head_and_the_row_is_the_count_test() {
  let heads = [j.head_json("s-1", [#("new_cards", j.i(5))])]
  let fresh = fn(id) { j.card_json(id, [#("age", j.s("new"))]) }
  let rows = [j.row_json("s-1", "current", [fresh("a"), fresh("b")], [])]
  let plan = rule.plan(j.one_session(heads, rows))
  let assert [session] = plan.cards

  assert rule.count_words(session.facts) == "5 new"
}

pub fn the_rows_mark_is_the_mark_when_there_is_a_row_test() {
  let heads = [j.head_json("s-1", [])]
  let rows = [j.row_json("s-1", "current", [], [#("mark", json.Null)])]
  let plan = rule.plan(j.one_session(heads, rows))
  let assert [other] = plan.others

  // The row says there is no mark, so the head's mark is not used.
  assert other.facts.mark == None
  assert other.reason == rule.NoMarkYet
  assert rule.reason_words(other.reason) == "Not marked by you yet"
}

pub fn a_rewind_reset_gives_the_rewound_reason_test() {
  let heads = [j.head_json("s-1", [])]
  let rows = [
    j.row_json("s-1", "current", [], [
      #("mark", json.Null),
      #("mark_reset", j.s("rewind")),
    ]),
  ]
  let plan = rule.plan(j.one_session(heads, rows))
  let assert [other] = plan.others

  assert other.reason == rule.RewoundSince
  assert rule.reason_words(other.reason)
    == "Not caught up yet: this session was rewound"
}

pub fn a_reset_word_the_page_does_not_know_is_no_reason_test() {
  let heads = [j.head_json("s-1", [])]
  let rows = [
    j.row_json("s-1", "current", [], [
      #("mark", json.Null),
      #("mark_reset", j.s("moved")),
    ]),
  ]
  let plan = rule.plan(j.one_session(heads, rows))
  let assert [other] = plan.others

  assert other.reason == rule.NoMarkYet
}

pub fn the_heads_mark_is_the_mark_when_there_is_no_row_test() {
  let plan = rule.plan(j.one_session([j.head_json("s-1", [])], []))
  let assert [other] = plan.others

  assert other.facts.mark == Some(insights_feed.Mark(10, 1, 900))
}

pub fn marks_need_a_brief_of_at_least_one_test() {
  let assert [head] =
    j.heads_of([
      j.head_json("s-1", [
        #("mark", j.o([#("seq", j.i(1)), #("brief", j.i(0)), #("at", j.i(1))])),
      ]),
    ])

  assert head.mark == None
}

// --- statuses and kinds ----------------------------------------------------------

fn statuses() -> List(#(String, Int, String)) {
  [
    #("current", 1, "Nothing new"),
    #("behind", 1, "Nothing new"),
    #("working", 1, "Catching up"),
    #("off", 1, "Insights off"),
    #("no_route", 1, "No summarize model is set"),
    #("consent", 1, "Needs approval again"),
    #("budget", 1, "Budget reached"),
    #("limit", 1, "Size limit reached"),
    #("failed", 1, "Insights could not be updated"),
    #("too_large", 1, "Too large to show"),
    #("not_read", 0, "Not read yet"),
    #("a-later-status", 0, "Not read yet"),
  ]
}

pub fn every_status_keeps_its_cards_and_gives_its_reason_test() {
  list.each(statuses(), fn(entry) {
    let #(word, kept, reason) = entry
    let heads = [j.head_json("s-1", [#("status", j.s(word))])]
    let rows = [j.row_json("s-1", word, [j.card_json("c1", [])], [])]
    let context = j.one_session(heads, rows)

    // The row keeps what was sent, except for a status that is not read.
    let assert [row] = context.rows
    assert list.length(row.cards) == kept

    // In the row of others, the reason is the status's.
    let assert [other] = rule.plan(context).others
    assert rule.reason_words(other.reason) == reason
    assert case reason {
      "Nothing new" -> word == "current" || word == "behind"
      _ -> True
    }

    // On a card of its own, a status says the same words, except a calm one.
    let assert [session] = rule.plan(j.needing(context)).cards
    let words = list.map(session.notes, rule.reason_words)

    assert case reason {
      "Nothing new" -> words == []
      _ -> list.contains(words, reason)
    }
  })
}

pub fn every_kind_word_is_read_and_drawn_test() {
  let kinds = [
    #("status", "Status"),
    #("decision", "Decision by the agent"),
    #("result", "Result"),
    #("change", "Change"),
    #("milestone", "Milestone"),
    #("blocker", "Blocker"),
    #("caveat", "Caveat"),
    #("event", "Event"),
    #("progress", "Progress"),
    #("asked", "Asked"),
    #("chose", "Chose"),
    #("approved", "Approved"),
    #("limited", "Limited"),
    #("ruled_out", "Ruled out"),
    #("corrected", "Corrected"),
    #("answered", "Answered"),
    #("gap", "Not summarized"),
    #("count", "Counted"),
    #("waiting", "May be waiting"),
    #("settled", "Settled"),
    #("a-later-kind", "Note"),
  ]

  list.each(kinds, fn(pair) {
    assert rule.kind_words(card_of([#("kind", j.s(pair.0))]).kind) == pair.1
  })
}

pub fn every_group_word_is_read_test() {
  let groups = [
    #("waiting", insights_feed.InWaiting),
    #("where", insights_feed.InWhere),
    #("results", insights_feed.InResults),
    #("choices", insights_feed.InChoices),
    #("changes", insights_feed.InChanges),
    #("people", insights_feed.InPeople),
    #("counted", insights_feed.InCounted),
    #("a-later-group", insights_feed.InOther),
  ]

  list.each(groups, fn(pair) {
    assert card_of([#("group", j.s(pair.0))]).group == pair.1
  })
}

pub fn every_source_and_age_word_is_read_test() {
  let sources = [
    #("brief", insights_feed.FromBrief),
    #("fact", insights_feed.FromFact),
    #("claim", insights_feed.FromClaim),
    #("answer", insights_feed.FromAnswer),
    #("quote", insights_feed.FromQuote),
    #("gap", insights_feed.FromGap),
    #("harness", insights_feed.FromHarness),
    #("a-later-source", insights_feed.NoSource),
  ]
  let ages = [
    #("new", card.New),
    #("before", card.Before),
    #("unmarked", card.Unmarked),
    #("a-later-age", card.Unmarked),
  ]

  list.each(sources, fn(pair) {
    assert card_of([#("source", j.s(pair.0))]).source == pair.1
  })
  list.each(ages, fn(pair) {
    assert card_of([#("age", j.s(pair.0))]).age == pair.1
  })
}

pub fn a_missing_or_wrong_word_damages_the_card_but_an_unknown_one_does_not_test() {
  let words = ["group", "kind", "source", "age"]

  list.each(words, fn(name) {
    let missing = j.o(j.without(j.fields_of(j.card_json("c1", [])), name))
    let wrong = j.card_json("c1", [#(name, j.i(3))])
    let row = fn(card) {
      j.row_json("s-1", "current", [card, j.card_json("c2", [])], [])
    }

    list.each([missing, wrong], fn(card) {
      let assert [read] = j.rows_of([row(card)])

      assert list.map(read.cards, fn(card) { card.id }) == ["c2"]
      assert read.completeness == insights_feed.Incomplete
      assert read.damage == [insights_feed.LostCard]
    })
  })
}

// --- ids ---------------------------------------------------------------------------

pub fn a_card_id_is_one_to_sixty_four_safe_characters_test() {
  let long = "a" <> string_of(63, "b")
  let too_long = "a" <> string_of(64, "b")
  let good = ["f60", "b1795529160000.r0", "a:ask-sample-01", "h:failed", long]
  let bad = ["", "a b", "a/b", "a\tb", "a\nb", "é", too_long, "a#b"]

  list.each(good, fn(id) {
    let assert [row] =
      j.rows_of([j.row_json("s-1", "current", [j.card_json(id, [])], [])])

    assert list.length(row.cards) == 1
  })
  list.each(bad, fn(id) {
    let assert [row] =
      j.rows_of([j.row_json("s-1", "current", [j.card_json(id, [])], [])])

    assert row.cards == []
    assert row.completeness == insights_feed.Incomplete
  })
}

fn string_of(count: Int, letter: String) -> String {
  list.repeat(letter, count) |> list.fold("", fn(all, one) { all <> one })
}

// --- groups of people --------------------------------------------------------------

fn reader() -> json.JsonValue {
  j.o([
    #("from", j.s("reader")),
    #("role", j.s("person")),
    #("principal", j.s("p-reader")),
    #("name", j.s("You")),
    #("same", json.Null),
  ])
}

fn stranger() -> json.JsonValue {
  j.o([
    #("from", j.s("other")),
    #("role", j.s("person")),
    #("principal", json.Null),
    #("name", json.Null),
    #("same", json.Null),
  ])
}

pub fn a_left_entry_for_the_reader_is_the_readers_group_even_alone_test() {
  let entry =
    j.o([
      #("group", j.s("people")),
      #("by", reader()),
      #("cards", j.i(1)),
      #("open", j.i(0)),
    ])
  let assert [row] =
    j.rows_of([
      j.row_json("s-1", "current", [j.card_json("c1", [])], [
        #("left", j.a([entry])),
      ]),
    ])
  let layout = rule.layout(row)
  let assert Ok(block) =
    list.find(layout.blocks, fn(block) { block.key == rule.KeyMine })

  assert block.title == "From your messages"
  assert block.cards == []
  assert block.left == Some(rule.LeftOut(1, 0))
}

pub fn people_without_a_principal_share_one_group_test() {
  let entry =
    j.o([
      #("group", j.s("people")),
      #("by", json.Null),
      #("cards", j.i(2)),
      #("open", j.i(0)),
    ])
  let card =
    j.card_json("c1", [
      #("group", j.s("people")),
      #("source", j.s("claim")),
      #("age", j.s("new")),
      #("by", stranger()),
    ])
  let assert [row] =
    j.rows_of([
      j.row_json("s-1", "current", [card], [#("left", j.a([entry]))]),
    ])
  let layout = rule.layout(row)

  assert list.map(layout.blocks, fn(block) { block.title })
    == ["From another person's messages"]
  let assert [block] = layout.blocks

  assert list.length(block.cards) == 1
  assert block.left == Some(rule.LeftOut(2, 0))
}

pub fn a_principal_is_opaque_and_names_its_own_group_test() {
  let card =
    j.card_json("c1", [
      #("group", j.s("people")),
      #("age", j.s("new")),
      #(
        "by",
        j.o([
          #("from", j.s("other")),
          #("role", j.s("person")),
          #("principal", j.s("p\tx")),
          #("name", j.s("Sam")),
          #("same", json.Null),
        ]),
      ),
    ])
  let assert [row] = j.rows_of([j.row_json("s-1", "current", [card], [])])
  let assert [read] = row.cards
  let assert Some(by) = read.by

  assert by.principal == Some("p\tx")
  assert session_brief.untrusted_text(option.unwrap(
      by.name,
      session_brief.untrusted(""),
    ))
    == "Sam"
  assert list.map(rule.layout(row).blocks, fn(block) { block.title })
    == ["From Sam's messages"]
}

// --- the settled kind ---------------------------------------------------------------

fn settled_json(id: String, age: String) -> json.JsonValue {
  j.card_json(id, [
    #("group", j.s("results")),
    #("kind", j.s("settled")),
    #("age", j.s(age)),
  ])
}

pub fn a_settled_card_is_in_results_and_is_no_open_problem_test() {
  let assert [row] =
    j.rows_of([j.row_json("s-1", "current", [settled_json("c1", "new")], [])])
  let assert [read] = row.cards

  assert read.kind == insights_feed.Known(card.Settled)
  assert read.group == insights_feed.InResults
  assert !rule.is_open_problem(read)
  assert !rule.is_gap(read)

  let plan =
    rule.plan(
      j.one_session([j.head_json("s-1", [])], [
        j.row_json("s-1", "current", [settled_json("c1", "new")], []),
      ]),
    )
  let strip = rule.strip(plan)

  assert strip.problems == []
  assert strip.waiting == []
  assert list.all(plan.others, fn(other) {
    rule.open_problems(other.facts) == 0
  })
}

pub fn a_settled_card_from_before_the_mark_goes_in_the_fold_test() {
  let assert [row] =
    j.rows_of([
      j.row_json("s-1", "current", [settled_json("c1", "before")], []),
    ])
  let layout = rule.layout(row)

  assert list.map(layout.before, fn(card) { card.id }) == ["c1"]
  assert layout.blocks == []
}

// --- gaps and counts ---------------------------------------------------------------

pub fn a_gap_from_before_the_mark_stays_in_its_group_and_is_not_open_test() {
  let gap =
    j.card_json("g1", [
      #("group", j.s("counted")),
      #("kind", j.s("gap")),
      #("source", j.s("gap")),
      #("age", j.s("before")),
    ])
  let assert [row] = j.rows_of([j.row_json("s-1", "current", [gap], [])])
  let layout = rule.layout(row)
  let assert [read] = row.cards

  assert layout.before == []
  assert list.map(layout.blocks, fn(block) { block.title })
    == ["Counted by Loom"]
  assert !rule.is_open_problem(read)
  assert rule.is_gap(read)

  let plan =
    rule.plan(
      j.one_session([j.head_json("s-1", [])], [
        j.row_json("s-1", "current", [gap_json()], []),
      ]),
    )
  let strip = rule.strip(plan)
  let assert [other] = plan.others

  assert strip.problems == []
  assert strip.waiting == []
  assert rule.open_problems(other.facts) == 0
  assert other.reason == rule.UnreadRecords
}

fn gap_json() -> json.JsonValue {
  j.card_json("g1", [
    #("group", j.s("counted")),
    #("kind", j.s("gap")),
    #("source", j.s("gap")),
    #("age", j.s("before")),
  ])
}

pub fn a_person_named_you_is_told_apart_in_a_groups_title_test() {
  let card =
    j.card_json("c1", [
      #("group", j.s("people")),
      #("source", j.s("claim")),
      #("age", j.s("new")),
      #(
        "by",
        j.o([
          #("from", j.s("other")),
          #("role", j.s("person")),
          #("principal", j.s("p-x")),
          #("name", j.s(" you ")),
          #("same", json.Null),
        ]),
      ),
    ])
  let assert [row] = j.rows_of([j.row_json("s-1", "current", [card], [])])

  assert list.map(rule.layout(row).blocks, fn(block) { block.title })
    == ["From you (another person)'s messages"]
}

pub fn a_damaged_count_of_newer_records_never_covers_everything_test() {
  let exact = j.fields_of(j.head_json("s-1", [#("newer", j.s("exact"))]))
  let damaged = [
    j.o(j.with(exact, [#("newer_records", j.s("14"))])),
    j.o(j.with(exact, [#("newer_records", j.i(-1))])),
    j.o(j.with(exact, [#("newer_records", json.Null)])),
    j.o(j.without(exact, "newer_records")),
  ]

  list.each(damaged, fn(head) {
    let assert [read] = j.heads_of([head])

    assert rule.newer_words(read) == None
  })
}

pub fn two_people_with_unusual_principals_have_their_own_groups_test() {
  let from = fn(id, principal, name) {
    j.card_json(id, [
      #("group", j.s("people")),
      #("source", j.s("claim")),
      #("age", j.s("new")),
      #(
        "by",
        j.o([
          #("from", j.s("other")),
          #("role", j.s("person")),
          #("principal", j.s(principal)),
          #("name", j.s(name)),
          #("same", json.Null),
        ]),
      ),
    ])
  }
  let cards = [from("c1", "a@x", "Sam"), from("c2", "b@x", "Kim")]
  let assert [row] = j.rows_of([j.row_json("s-1", "current", cards, [])])

  assert list.map(rule.layout(row).blocks, fn(block) { block.title })
    == ["From Sam's messages", "From Kim's messages"]
}

pub fn an_empty_principal_is_no_principal_test() {
  let card =
    j.card_json("c1", [
      #("group", j.s("people")),
      #("source", j.s("claim")),
      #("age", j.s("new")),
      #(
        "by",
        j.o([
          #("from", j.s("other")),
          #("role", j.s("person")),
          #("principal", j.s("")),
          #("name", j.s("Sam")),
          #("same", json.Null),
        ]),
      ),
    ])
  let assert [row] = j.rows_of([j.row_json("s-1", "current", [card], [])])

  assert list.map(rule.layout(row).blocks, fn(block) { block.title })
    == ["From another person's messages"]
}
