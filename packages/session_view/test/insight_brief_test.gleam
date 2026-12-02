//// The brief request and its line checks, and the open rows that keep a
//// blocker or caveat visible whatever happens to a line.

import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/set
import gleam/string
import insight_support as support
import session_view/insight
import session_view/insight/answer.{LineItem}
import session_view/insight/brief
import session_view/insight/fact.{type Fact}
import session_view/insight/prompt
import session_view/insight/record
import session_view/insight/render
import session_view/insight/state

fn current(one: Fact) -> state.Derived {
  support.derived(one, state.Current)
}

fn blocker(n: Int) -> Fact {
  support.stored(n, fact.Blocker, fact.FromResult, ["e1"], [])
}

fn milestone(n: Int) -> Fact {
  support.stored(n, fact.Milestone, fact.FromResult, ["e1"], [])
}

fn given(
  where: List(answer.LineItem),
  open: List(answer.LineItem),
) -> answer.Brief {
  answer.Brief(where, [], [], open, [], 0)
}

fn check(facts: List(state.Derived), model: answer.Brief) -> brief.Checked {
  brief.check(model, facts, ["Alice"], 100, 0)
}

pub fn a_line_must_cite_a_fact_that_exists_test() {
  let facts = [current(milestone(1))]
  let done =
    check(
      facts,
      given(
        [
          LineItem("cites nothing", []),
          LineItem("cites a message", ["r1"]),
          LineItem("cites a missing fact", ["f9"]),
          LineItem("fine", ["f1"]),
        ],
        [],
      ),
    )

  assert list.map(done.brief.where, fn(line) { line.text }) == ["fine"]
  assert done.drops.line_no_cite == 1
  assert done.drops.line_unknown_fact == 2
}

pub fn a_line_may_not_cite_a_fact_whose_words_were_withheld_test() {
  let withheld = fact.Fact(..blocker(1), says: fact.Withheld(fact.ByAgent))
  let done =
    check([current(withheld)], given([LineItem("restated", ["f1"])], []))

  assert done.brief.where == []
  assert done.drops.line_unknown_fact == 1
}

pub fn a_line_that_says_what_a_person_decided_is_dropped_even_with_a_source_test() {
  let facts = [current(milestone(1))]
  let done =
    check(
      facts,
      given(
        [
          LineItem("The owner asked for a fix without changing other retries.", [
            "f1",
          ]),
          LineItem("The agent fixed the retry loop.", ["f1"]),
        ],
        [],
      ),
    )

  assert list.map(done.brief.where, fn(line) { line.text })
    == ["The agent fixed the retry loop."]
  assert done.drops.person_decision == 1
}

pub fn a_line_naming_a_principal_is_dropped_too_test() {
  let facts = [current(milestone(1))]
  let done =
    check(facts, given([LineItem("Alice approved the merge.", ["f1"])], []))

  assert done.brief.where == []
}

pub fn an_open_line_must_cite_an_open_fact_test() {
  let facts = [current(milestone(1)), current(blocker(2))]
  let done =
    check(
      facts,
      given([], [
        LineItem("done already", ["f1"]),
        LineItem("still blocked", ["f2"]),
      ]),
    )

  assert list.map(done.brief.open, fn(line) { line.text }) == ["still blocked"]
  assert done.drops.line_not_open == 1
}

pub fn a_line_over_the_length_limit_is_dropped_test() {
  let facts = [current(milestone(1))]
  let done =
    check(facts, given([LineItem(string.repeat("x", 401), ["f1"])], []))

  assert done.brief.where == []
  assert done.drops.line_too_long == 1
}

pub fn where_it_stands_holds_three_lines_test() {
  let facts = [current(milestone(1))]
  let lines =
    list.map(support.upto(5), fn(i) {
      LineItem("line " <> int.to_string(i), ["f1"])
    })
  let done = check(facts, given(lines, []))

  assert list.length(done.brief.where) == 3
  assert done.drops.line_cut == 2
}

pub fn the_line_limit_cuts_from_the_end_of_the_longest_list_test() {
  let facts = [current(milestone(1))]
  let many = fn(prefix) {
    list.map(support.upto(12), fn(i) {
      LineItem(prefix <> int.to_string(i), ["f1"])
    })
  }
  let model = answer.Brief([], many("d"), many("r"), [], [], 0)
  let done = brief.check(model, facts, [], 0, 0)

  assert list.length(done.brief.decisions) + list.length(done.brief.results)
    == 14
  assert done.drops.line_cut == 10
  // The first line of each list survives, because it was written to matter
  // most.
  let assert [first, ..] = done.brief.decisions

  assert first.text == "d1"
}

pub fn the_line_limit_grows_with_the_session_and_is_capped_test() {
  assert brief.line_limit(0) == 14
  assert brief.line_limit(100) == 15
  assert brief.line_limit(525) == 32
  assert brief.line_limit(1_000_000) == 32
}

// A stored brief holds only the model's lines. The row for an open blocker that
// no line cites is built by `assemble` from the current facts
// (`insight_assemble_test`), so the brief stores none.
pub fn an_open_blocker_that_no_line_cites_stores_no_row_test() {
  let facts = [current(blocker(1))]
  let done = check(facts, given([], []))

  assert done.brief.open == []
}

pub fn a_dropped_line_stores_nothing_in_its_place_test() {
  let facts = [current(blocker(1))]
  let done =
    check(
      facts,
      given([], [LineItem("The owner approved waiting on this.", ["f1"])]),
    )

  assert done.drops.person_decision == 1
  assert done.brief.open == []
}

pub fn a_cut_never_empties_the_open_list_test() {
  let caveat = support.stored(30, fact.Caveat, fact.FromResult, ["e1"], [])
  let facts = [current(milestone(1)), current(caveat)]
  let many =
    list.map(support.upto(40), fn(i) {
      LineItem("r" <> int.to_string(i), ["f1"])
    })
  let model =
    answer.Brief([], [], many, [LineItem("the caveat", ["f30"])], [], 0)
  let done = brief.check(model, facts, [], 0, 0)

  // The results are cut to the limit, and a list of one line is never emptied,
  // so the caveat's own line stays.
  let cited = list.flat_map(done.brief.open, fn(line) { line.cites })

  assert cited == [30]
}

pub fn a_line_changed_since_it_was_written_is_marked_test() {
  let line = brief.Line("x", [1], [#(1, state.Current)])
  let now_closed = support.derived(blocker(1), state.Closed(fact.Resolves, 2))

  assert !brief.changed(line, [current(blocker(1))])
  assert brief.changed(line, [now_closed])
  assert brief.changed(line, [])
}

pub fn a_checked_line_records_the_states_of_its_facts_test() {
  let facts = [current(milestone(1))]
  let done = check(facts, given([LineItem("ok", ["f1"])], []))
  let assert [line] = done.brief.where

  assert line.states == [#(1, state.Current)]
  assert done.brief.through == 1
  assert done.brief.at == 100
}

// ---------------------------------------------------------------------------
// The requests
// ---------------------------------------------------------------------------

pub fn the_brief_request_holds_facts_and_states_and_nothing_else_test() {
  let facts = [
    current(milestone(1)),
    support.derived(blocker(2), state.Closed(fact.Resolves, 3)),
    support.derived(blocker(4), state.ClaimedClosed(fact.Resolves, 5)),
  ]
  let text = prompt.brief(facts, 14, support.sending())

  assert string.contains(text, "f1 [milestone, basis: result, current,")
  assert string.contains(text, "settled by f3")
  assert string.contains(text, "open, though f5 says it is settled")
  assert string.contains(text, "at most 14 lines")
  assert string.contains(text, "You are given no message from a person")
  assert !string.contains(text, "<records>")
  assert !string.contains(text, "<claims>")
}

pub fn a_withheld_fact_is_not_in_the_brief_request_test() {
  let withheld =
    fact.Fact(
      ..blocker(1),
      says: fact.Withheld(fact.ByAgent),
      quote: "I need sign-off before merging",
    )
  let text =
    prompt.brief(
      [current(withheld), current(milestone(2))],
      14,
      support.sending(),
    )

  assert !string.contains(text, "sign-off")
  assert !string.contains(text, "f1 [")
  assert string.contains(text, "f2 [")
}

pub fn the_brief_request_has_no_slot_for_a_person_s_words_test() {
  // The request is built from `Derived` facts alone, so a limit that only an
  // agent's own todo list set cannot be repeated from a person's message.
  let records = [
    support.person(1, "Alice", "please fix the retry loop"),
    support.calling(2, "", [
      record.Call("todo", "", "{\"items\":[\"do not change other retries\"]}"),
    ]),
  ]
  let fact_from_todo =
    fact.Fact(
      ..milestone(1),
      says: fact.Says("The agent fixed the retry loop.", None),
    )
  let text = prompt.brief([current(fact_from_todo)], 14, support.sending())

  assert list.length(records) == 2
  assert !string.contains(text, "please fix the retry loop")
  assert !string.contains(text, "other retries")
}

pub fn the_extraction_request_carries_earlier_facts_and_the_records_test() {
  let records = [
    support.person(1, "Alice", "start the work"),
    support.agent(2, "Starting."),
  ]
  let part = support.one_part(records)
  let earlier = [current(blocker(7))]
  let text = prompt.extraction(part, earlier, support.sending())

  assert string.contains(
    text,
    "<earlier_facts>\nf7 [blocker, basis: result, current,",
  )
  assert string.contains(text, "[r1 Nov 30 14:41 PERSON Alice] start the work")
  assert string.contains(text, "[r2 Nov 30 14:42 AGENT] Starting.")
  assert string.contains(text, "A missing fact is not evidence")
  assert string.contains(text, "A result names what it ran on")
  assert string.contains(
    text,
    "a saved note can be older than the record that carries it",
  )
}

// The model is told how much a part may add, in the limits' own numbers, and
// which to write first, because validation keeps the first 60 facts and 30
// claims and counts the rest unread.
pub fn the_extraction_request_states_the_limit_of_a_part_test() {
  let part = render.Part(0, [], 0, render.Trailing)
  let text = prompt.extraction(part, [], support.sending())

  assert string.contains(
    text,
    "- Save at most 60 facts and 30 claims from this part. If there are more, write the blockers and caveats first, because anything after the limit is dropped unread.",
  )
  // The sentence's numbers are the limits that validation holds.
  assert insight.part_facts_most == 60
  assert insight.part_claims_most == 30
  // The brief request is not told it.
  assert !string.contains(
    prompt.brief([], 14, support.sending()),
    "Save at most",
  )
}

pub fn the_extraction_request_with_no_earlier_facts_says_none_test() {
  let part = render.Part(0, [], 0, render.Trailing)

  assert string.contains(
    prompt.extraction(part, [], support.sending()),
    "<earlier_facts>\nnone\n",
  )
}

pub fn a_withheld_fact_reaches_extraction_only_as_its_quote_test() {
  let withheld =
    fact.Fact(
      ..blocker(7),
      says: fact.Withheld(fact.ByAgent),
      quote: "I need sign-off before merging",
    )
  let part = render.Part(0, [], 0, render.Trailing)
  let text = prompt.extraction(part, [current(withheld)], support.sending())

  assert string.contains(
    text,
    "f7 [blocker] The agent wrote: \"I need sign-off before merging\"",
  )
}

// A withheld fact stores its author, and after a session moves here the stored
// name can be that of a person this daemon does not know. A name must not go to
// a provider on the strength of a stored cell, so a person is written as "A
// person" and the other authors are written as they were.
pub fn a_withheld_persons_name_never_reaches_a_request_test() {
  let part = render.Part(0, [], 0, render.Trailing)
  let withheld = fn(n, author) {
    fact.Fact(
      ..blocker(n),
      says: fact.Withheld(author),
      quote: "I need sign-off before merging",
    )
  }
  let text =
    prompt.extraction(
      part,
      [
        current(withheld(7, fact.ByPerson("Mallory Stranger", "owner-9f3a"))),
        current(withheld(8, fact.ByTool("bash"))),
        current(withheld(9, fact.BySubagent)),
        current(withheld(10, fact.ByAttachment)),
        current(withheld(11, fact.ByOther("An article says"))),
      ],
      support.sending(),
    )

  assert string.contains(
    text,
    "f7 [blocker] A person wrote: \"I need sign-off before merging\"",
  )
  assert !string.contains(text, "Mallory")
  assert !string.contains(text, "owner-9f3a")
  assert string.contains(text, "f8 [blocker] The bash result says: ")
  assert string.contains(text, "f9 [blocker] A sub-agent wrote: ")
  assert string.contains(
    text,
    "f10 [blocker] Material attached to a message says: ",
  )
  assert string.contains(text, "f11 [blocker] An article says: ")
}

pub fn a_secret_in_a_fact_is_masked_in_both_requests_test() {
  let leaky =
    fact.Fact(
      ..milestone(1),
      says: fact.Says(
        "deployed with sk-abcdefghijklmnopqrstuvwxyz0123",
        Some("key ghp_abcdefghijklmnopqrstuvwxyz"),
      ),
    )
  let part = render.Part(0, [], 0, render.Trailing)
  let extraction = prompt.extraction(part, [current(leaky)], support.sending())
  let writing = prompt.brief([current(leaky)], 14, support.sending())

  assert !string.contains(extraction, "sk-abcdefghij")
  assert !string.contains(writing, "sk-abcdefghij")
  assert !string.contains(writing, "ghp_abcdefghij")
}

// The cards word a row's settlement with these two sentences. A settler that
// was corrected never says "which no tool result shows", because it may have
// had one.
pub fn the_settlement_sentences_are_worded_exactly_test() {
  assert brief.claimed_settled_words(2)
    == "The agent says this is settled (f2), which no tool result shows."

  let corrected = brief.corrected_settlement_words(2, 3)

  assert corrected
    == "It was marked settled by f2, and that was later corrected by f3."
  assert !string.contains(corrected, "no tool result shows")
}

pub fn a_reopened_fact_is_worded_for_the_model_test() {
  let text =
    prompt.brief(
      [support.derived(milestone(1), state.Reopened(fact.Resolves, 2, 3))],
      14,
      support.sending(),
    )

  assert string.contains(
    text,
    "open again: f2 had settled it, and f3 corrected that",
  )
}

pub fn a_citation_outside_open_or_untested_is_no_open_line_test() {
  let facts = [current(blocker(1))]
  let model =
    answer.Brief(
      [],
      [],
      [],
      [],
      [LineItem("found and fixed, says the agent", ["f1"])],
      0,
    )
  let done = check(facts, model)

  // The changes line stays and is no line under "Open or untested", so the
  // blocker is shown by a row that `assemble` builds.
  assert list.map(done.brief.changes, fn(line) { line.cites }) == [[1]]
  assert done.brief.open == []
}

pub fn a_line_cites_one_to_twelve_facts_test() {
  let facts = list.map(support.upto(13), fn(n) { current(milestone(n)) })
  let ids = fn(count) {
    list.map(support.upto(count), fn(n) { "f" <> int.to_string(n) })
  }
  let done =
    check(
      facts,
      given([LineItem("twelve", ids(12)), LineItem("thirteen", ids(13))], []),
    )

  assert list.map(done.brief.where, fn(line) { line.text }) == ["twelve"]
  assert done.drops.line_too_many_cites == 1
}

// Only a line under "Open or untested" stands in for an open fact, whatever
// the other sections cite.
pub fn covered_is_what_the_open_section_cites_test() {
  assert brief.covered([
      #(brief.Where, [1, 2]),
      #(brief.Open, [3, 4]),
      #(brief.Changes, [5]),
      #(brief.Open, [4, 6]),
    ])
    == set.from_list([3, 4, 6])

  assert brief.covered([]) == set.new()
  assert brief.covered([#(brief.Decisions, [1]), #(brief.Results, [2])])
    == set.new()
}
