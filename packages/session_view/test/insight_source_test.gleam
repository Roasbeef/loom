//// Which records stand behind a card, and how `insights.source` shows them
//// (protocol-change/135, section 7): the id grammar of facts, claims, answers
//// and brief lines, the cap of four cited records, the accepted agent
//// message, and a record the lineage no longer holds. Everything is made up.

import gleam/list
import gleam/option.{None, Some}
import insight_support as support
import session_view/insight/assemble.{Chosen}
import session_view/insight/brief
import session_view/insight/fact
import session_view/insight/reply
import session_view/insight/source

fn a_fact(n: Int, cites: List(String)) -> fact.Fact {
  support.stored(n, fact.Milestone, fact.FromResult, cites, [])
}

fn a_claim(accepts: option.Option(fact.Accepts)) -> fact.Claim {
  fact.Claim(
    n: 7,
    act: fact.Approved,
    text: "approved the plan",
    principal: "principal-Alice",
    name: "Alice",
    message: "e2",
    quote: "go ahead",
    accepts:,
    at: support.base_ms,
  )
}

fn a_brief() -> brief.Brief {
  let line = brief.Line("the work is done", [1, 2], [])
  brief.Brief(
    at: 1234,
    through: 2,
    where: [line],
    decisions: [],
    results: [],
    open: [brief.Line("one more thing", [2], []), line],
    changes: [],
    covers: None,
    number: 3,
    model: "a-model",
    since: [],
  )
}

fn stored() -> source.Stored {
  source.Stored(
    brief: Some(a_brief()),
    facts: [a_fact(1, ["e1", "e2"]), a_fact(2, ["e2", "e3", "e4", "e5", "e6"])],
    claims: [
      a_claim(Some(fact.Accepts(entry: "e1", quote: "do it"))),
    ],
    answers: [
      Chosen(
        ask: "ask-0123456789",
        principal: "principal-Alice",
        name: "Alice",
        question: "q",
        answer: "a",
        message: "e3",
      ),
    ],
  )
}

fn lineage() {
  [
    support.agent(1, "I will do the work."),
    support.person(2, "Alice", "go ahead"),
    support.agent(3, "Done."),
    support.result(4, "bash", "ok"),
  ]
}

pub fn a_fact_names_its_own_cites_and_at_most_four_test() {
  assert source.wanted(stored(), "f1")
    == Ok(source.Wanted(cited: ["e1", "e2"], accepted: None))
  assert source.wanted(stored(), "f2")
    == Ok(source.Wanted(cited: ["e2", "e3", "e4", "e5"], accepted: None))
}

pub fn a_claim_names_its_message_and_the_message_it_accepts_test() {
  assert source.wanted(stored(), "c7")
    == Ok(source.Wanted(cited: ["e2"], accepted: Some("e1")))
}

pub fn an_answer_names_the_message_that_delivered_it_test() {
  assert source.wanted(stored(), "a:ask-0123456789")
    == Ok(source.Wanted(cited: ["e3"], accepted: None))
}

pub fn a_line_names_the_cites_of_its_facts_once_each_test() {
  // The first line cites facts 1 and 2, which share `e2`.
  assert source.wanted(stored(), "b1234.w1")
    == Ok(source.Wanted(cited: ["e1", "e2", "e3", "e4"], accepted: None))
  assert source.wanted(stored(), "b1234.o1")
    == Ok(source.Wanted(cited: ["e2", "e3", "e4", "e5"], accepted: None))
  assert source.wanted(stored(), "b1234.o2")
    == Ok(source.Wanted(cited: ["e1", "e2", "e3", "e4"], accepted: None))
}

pub fn an_id_the_insights_do_not_hold_names_nothing_test() {
  let unknown = [
    "f3", "c8", "a:ask-ffffffffff", "b1234.w2", "b999.w1", "b1234.x1", "", "g5",
    "h:failed", "F1", "f01", "fx",
  ]
  list.each(unknown, fn(id) {
    assert source.wanted(stored(), id) == Error(Nil)
  })

  // A line needs a brief to be in.
  let without = source.Stored(..stored(), brief: None)
  assert source.wanted(without, "b1234.w1") == Error(Nil)
}

pub fn the_wanted_records_are_shown_in_the_order_named_test() {
  let wants = source.Wanted(cited: ["e3", "e2"], accepted: Some("e1"))
  let assert Ok(shown) = source.sources(wants, support.rendered(lineage()))

  assert list.map(shown, fn(one) { one.entry }) == ["e3", "e2", "e1"]
  let assert [agent, person, accepted] = shown
  assert agent.by == reply.AgentRole
  assert agent.name == None
  assert person.by == reply.PersonRole
  assert person.name == Some("Alice")
  assert person.seq == Some(2)
  assert accepted.by == reply.AgentRole
  assert accepted.clipped == reply.Complete
}

pub fn a_record_off_the_branch_is_left_out_and_none_left_is_gone_test() {
  let rendered = support.rendered(lineage())
  let partial = source.Wanted(cited: ["e2", "gone"], accepted: None)
  let assert Ok([only]) = source.sources(partial, rendered)
  assert only.entry == "e2"

  let all_gone = source.Wanted(cited: ["gone"], accepted: Some("also-gone"))
  assert source.sources(all_gone, rendered) == Error(Nil)
}

pub fn a_tool_result_is_a_tool_and_a_cut_text_says_so_test() {
  let long = support.result(5, "bash", string_of(40_000))
  let rendered = support.rendered([long])
  let assert Ok([shown]) = source.sources(source.Wanted(["e5"], None), rendered)

  assert shown.by == reply.ToolRole
  assert shown.clipped == reply.Cut
}

fn string_of(count: Int) -> String {
  list.repeat("word ", count) |> list.fold("", fn(all, one) { all <> one })
}
