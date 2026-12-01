//// Validation: every rule of design section 4.3, and the counts each refusal
//// leaves behind.

import gleam/list
import gleam/option.{None, Some}
import gleam/set
import insight_support as support
import session_view/insight/answer
import session_view/insight/drops.{Drops}
import session_view/insight/fact
import session_view/insight/record
import session_view/insight/render
import session_view/insight/validate

const proposal =
  "I propose we fix the retry loop and then rerun the whole suite."

fn context() -> validate.Context {
  validate.Context(1, 1, set.from_list([1, 2]), [])
}

fn lineage() -> List(record.Record) {
  [
    support.agent(1, proposal),
    support.person(2, "Alice", "do the first part and keep the cache as it is"),
    support.result(3, "bash", "exit 0: 41 tests passed on commit abc1234"),
    support.agent(4, "CI is green on the merged head."),
  ]
}

fn run(facts: List(answer.FactItem), claims: List(answer.ClaimItem)) {
  validate.extract(
    answer.Extract(facts, claims, 0),
    support.one_part(lineage()),
    context(),
  )
}

pub fn a_fact_with_a_matching_quote_is_stored_with_a_number_test() {
  let item =
    support.fact_item("milestone", "41 tests passed", ["r3"], "41 tests passed")
  let done = run([item], [])
  let assert [one] = done.facts

  assert one.n == 1
  assert one.cites == ["e3"]
  assert one.kind == fact.Milestone
  assert done.drops == drops.none
}

pub fn numbers_continue_from_the_context_test() {
  let item = support.fact_item("event", "tests ran", ["r3"], "41 tests passed")
  let part = support.one_part(lineage())
  let done =
    validate.extract(
      answer.Extract([item, item], [], 0),
      part,
      validate.Context(..context(), next_fact: 7),
    )

  assert list.map(done.facts, fn(one) { one.n }) == [7, 8]
}

pub fn a_quote_found_in_no_record_drops_the_fact_test() {
  let item =
    support.fact_item("event", "x", ["r3"], "a sentence nobody wrote anywhere")

  assert run([item], []).facts == []
  assert run([item], []).drops == Drops(..drops.none, quote_unmatched: 1)
}

pub fn a_quote_in_one_other_record_repairs_the_citation_test() {
  let item =
    support.fact_item("event", "ci", ["r3"], "CI is green on the merged head.")
  let done = run([item], [])
  let assert [one] = done.facts

  assert one.cites == ["e3", "e4"]
  assert done.drops.repaired == 1
}

pub fn a_quote_in_two_other_records_is_not_repaired_test() {
  let records = [
    support.agent(1, "the same twenty character words appear here"),
    support.person(
      2,
      "Alice",
      "the same twenty character words appear here too",
    ),
    support.result(3, "bash", "something else entirely"),
  ]
  let item =
    support.fact_item("event", "x", ["r3"], "the same twenty character words")
  let done =
    validate.extract(
      answer.Extract([item], [], 0),
      support.one_part(records),
      context(),
    )

  assert done.facts == []
  assert done.drops.quote_unmatched == 1
}

pub fn a_citation_to_a_record_that_is_not_in_the_part_is_dropped_test() {
  let item = support.fact_item("event", "x", ["r99"], "41 tests passed")

  assert run([item], []).drops == Drops(..drops.none, no_cite: 1)
}

pub fn a_short_quote_proves_nothing_test() {
  let item = support.fact_item("event", "x", ["r3"], "exit 0")

  assert run([item], []).drops == Drops(..drops.none, quote_short: 1)
}

pub fn an_unknown_kind_text_that_is_empty_or_too_long_is_counted_test() {
  let bad_kind = support.fact_item("opinion", "x", ["r3"], "41 tests passed")
  let empty = support.fact_item("event", "  ", ["r3"], "41 tests passed")
  let long =
    support.fact_item("event", string_of(321), ["r3"], "41 tests passed")
  let done = run([bad_kind, empty, long], [])

  assert done.facts == []
  assert done.drops.bad_kind == 1
  assert done.drops.empty_text == 1
  assert done.drops.too_long == 1
}

fn string_of(n: Int) -> String {
  list.repeat("x", n) |> list.fold("", fn(acc, piece) { acc <> piece })
}

pub fn the_basis_is_a_result_only_for_a_tool_result_that_holds_the_quote_test() {
  let from_result =
    support.fact_item("milestone", "tests ran", ["r3"], "41 tests passed")
  let from_agent =
    support.fact_item(
      "milestone",
      "ci",
      ["r4"],
      "CI is green on the merged head.",
    )
  let done = run([from_result, from_agent], [])
  let assert [first, second] = done.facts

  assert first.basis == fact.FromResult
  assert second.basis == fact.FromClaim
}

pub fn a_sub_agent_report_and_notes_never_give_a_result_basis_test() {
  let records = [
    support.result(1, "agent_wait", "the child says the build passed on main"),
    support.result(2, "agent_notes", "saved note: the build passed on main too"),
    support.result(3, "ask", "the answer says the build passed on main"),
  ]
  let part = support.one_part(records)
  let items = [
    support.fact_item(
      "milestone",
      "a",
      ["r1"],
      "the child says the build passed",
    ),
    support.fact_item("milestone", "b", ["r2"], "saved note: the build passed"),
  ]
  let done = validate.extract(answer.Extract(items, [], 0), part, context())

  assert list.all(done.facts, fn(one) { one.basis == fact.FromClaim })
  assert list.length(done.facts) == 2
}

pub fn the_model_cannot_choose_the_basis_test() {
  // The answer type has no basis field, so there is nothing to choose.
  let item =
    support.fact_item(
      "milestone",
      "ci",
      ["r4"],
      "CI is green on the merged head.",
    )
  let assert [one] = run([item], []).facts

  assert one.basis == fact.FromClaim
}

pub fn a_link_points_only_to_a_fact_the_request_showed_and_never_forward_test() {
  let item =
    answer.FactItem(
      ..support.fact_item("event", "fixed", ["r3"], "41 tests passed"),
      links: [
        answer.LinkItem("resolves", "f1"),
        answer.LinkItem("resolves", "f9"),
        answer.LinkItem("corrects", "f2"),
        answer.LinkItem("invents", "f1"),
        answer.LinkItem("resolves", "r1"),
      ],
    )
  let part = support.one_part(lineage())
  // The request showed f1 and f2. This fact is number 2, so f2 is itself.
  let done =
    validate.extract(
      answer.Extract([item], [], 0),
      part,
      validate.Context(..context(), next_fact: 2),
    )
  let assert [one] = done.facts

  assert one.links == [fact.Link(fact.Resolves, 1)]
  assert done.drops.links_dropped == 4
}

pub fn a_decision_fact_that_says_what_a_person_decided_is_dropped_test() {
  let item =
    support.fact_item(
      "decision",
      "The owner approved the merge",
      ["r3"],
      "41 tests passed",
    )
  let done = run([item], [])

  assert done.facts == []
  assert done.drops.person_decision == 1
}

pub fn a_blocker_that_says_what_a_person_decided_is_kept_by_its_quote_test() {
  let item =
    support.fact_item(
      "blocker",
      "Blocked pending the owner's approval to merge",
      ["r4"],
      "CI is green on the merged head.",
    )
  let done = run([item], [])
  let assert [one] = done.facts

  assert one.says == fact.Withheld(fact.ByAgent)
  assert one.quote == "CI is green on the merged head."
  assert one.kind == fact.Blocker
  assert done.drops.withheld == 1
  assert done.drops.person_decision == 0
}

pub fn the_check_covers_the_reason_as_well_as_the_text_test() {
  let item =
    answer.FactItem(
      ..support.fact_item(
        "caveat",
        "Not tested on Windows",
        ["r3"],
        "41 tests passed",
      ),
      why: Some("you did not require it"),
    )
  let assert [one] = run([item], []).facts

  assert one.says == fact.Withheld(fact.ByTool("bash"))
}

pub fn a_principals_name_trips_the_check_test() {
  let item =
    support.fact_item(
      "decision",
      "Alice wanted a smaller patch",
      ["r3"],
      "41 tests passed",
    )

  assert run([item], []).drops.person_decision == 1
}

pub fn a_claim_needs_a_person_message_and_a_quote_in_what_they_sent_test() {
  let item =
    support.claim_item(
      "limited",
      "keep the cache as it is",
      "r2",
      "keep the cache as it is",
      None,
    )
  let done = run([], [item])
  let assert [one] = done.claims

  assert one.principal == "principal-Alice"
  assert one.name == "Alice"
  assert one.message == "e2"
  assert one.act == fact.Limited
  assert one.accepts == None
}

pub fn a_claim_citing_an_agent_or_tool_record_is_refused_test() {
  let from_agent =
    support.claim_item("chose", "x", "r1", "fix the retry loop", None)
  let from_tool =
    support.claim_item("chose", "x", "r3", "41 tests passed", None)
  let done = run([], [from_agent, from_tool])

  assert done.claims == []
  assert done.drops.not_a_person == 2
}

pub fn a_claim_whose_quote_is_not_in_the_message_is_refused_test() {
  let item =
    support.claim_item(
      "limited",
      "x",
      "r2",
      "without changing other retries",
      None,
    )
  let done = run([], [item])

  assert done.claims == []
  assert done.drops.quote_unmatched == 1
}

pub fn a_claim_quote_in_another_persons_message_is_dropped_not_moved_test() {
  let records = [
    support.person(1, "Alice", "start with the parser"),
    support.person(2, "Bo", "and then the lexer please"),
  ]
  let item =
    support.claim_item("asked", "lexer next", "r1", "and then the lexer", None)
  let done =
    validate.extract(
      answer.Extract([], [item], 0),
      support.one_part(records),
      context(),
    )

  // Moving it would credit Alice with Bo's words.
  assert done.claims == []
  assert done.drops.quote_unmatched == 1
}

pub fn a_claim_quote_in_the_same_principals_other_message_moves_there_test() {
  let records = [
    support.person(1, "Alice", "start with the parser"),
    support.person(2, "Alice", "and then the lexer please"),
  ]
  let item =
    support.claim_item("asked", "lexer next", "r1", "and then the lexer", None)
  let done =
    validate.extract(
      answer.Extract([], [item], 0),
      support.one_part(records),
      context(),
    )
  let assert [one] = done.claims

  assert one.message == "e2"
  assert done.drops.repaired == 1
}

pub fn a_repaired_claim_is_held_to_the_holders_minimum_length_test() {
  // The cited message is "hi", so by its length alone a 3-character quote passes. The
  // holder is the whole message "ok yes" (6 characters), so only a quote of
  // at least 6 characters is allowed there.
  let records = [
    support.person(1, "Alice", "hi"),
    support.person(2, "Alice", "ok yes"),
  ]
  let short = support.claim_item("approved", "approved", "r1", "yes", None)
  let done =
    validate.extract(
      answer.Extract([], [short], 0),
      support.one_part(records),
      context(),
    )

  assert done.claims == []
  assert done.drops.quote_short == 1
}

pub fn accepts_must_quote_the_nearest_agent_message_before_the_claim_test() {
  let ok =
    support.claim_item(
      "approved",
      "do the first part",
      "r2",
      "do the first part",
      Some("fix the retry loop"),
    )
  let wrong =
    support.claim_item(
      "approved",
      "do the first part",
      "r2",
      "do the first part",
      Some("rewrite everything"),
    )
  let done = run([], [ok, wrong])
  let assert [one] = done.claims

  assert one.accepts == Some(fact.Accepts("e1", "fix the retry loop"))
  assert done.drops.accepts_unmatched == 1
}

pub fn accepts_without_an_agent_message_before_is_refused_test() {
  let records = [support.person(1, "Alice", "do 1 and 2 and also 3")]
  let item =
    support.claim_item("approved", "x", "r1", "do 1 and 2", Some("do 1 and 2"))
  let done =
    validate.extract(
      answer.Extract([], [item], 0),
      support.one_part(records),
      context(),
    )

  assert done.claims == []
  assert done.drops.accepts_unmatched == 1
}

pub fn accepts_cannot_quote_an_older_agent_message_test() {
  let records = [
    support.agent(1, "Option one is to rewrite the lexer entirely."),
    support.agent(2, "Option two is to patch the lexer in place."),
    support.person(3, "Alice", "yes do option one please"),
  ]
  let item =
    support.claim_item(
      "approved",
      "x",
      "r3",
      "yes do option one",
      Some("rewrite the lexer entirely"),
    )
  let done =
    validate.extract(
      answer.Extract([], [item], 0),
      support.one_part(records),
      context(),
    )

  assert done.claims == []
  assert done.drops.accepts_unmatched == 1
}

pub fn a_bad_act_or_a_long_claim_is_counted_test() {
  let bad = support.claim_item("wished", "x", "r2", "keep the cache", None)
  let long =
    support.claim_item("asked", string_of(161), "r2", "keep the cache", None)
  let done = run([], [bad, long])

  assert done.drops.bad_act == 1
  assert done.drops.too_long == 1
}

pub fn malformed_items_from_the_decoder_are_carried_into_the_counts_test() {
  let done =
    validate.extract(
      answer.Extract([], [], 3),
      support.one_part(lineage()),
      context(),
    )

  assert done.drops.malformed == 3
}

pub fn fact_numbers_read_only_f_ids_test() {
  assert validate.fact_number("f12") == Ok(12)
  assert validate.fact_number("r12") == Error(Nil)
  assert validate.fact_number("f") == Error(Nil)
}

fn basis_of_tool(tool: String) -> fact.Basis {
  // Built by hand, because the renderer keeps only some tools' results.
  let one_record =
    render.Rendered(
      "r1",
      "e1",
      1,
      support.base_ms,
      render.ToolResult(tool, record.Succeeded),
      "the tool printed: all 41 checks finished",
      "",
      None,
    )
  let part = render.Part(0, [one_record], 40, render.Trailing)
  let item =
    support.fact_item(
      "milestone",
      "checks finished",
      ["r1"],
      "all 41 checks finished",
    )
  let done = validate.extract(answer.Extract([item], [], 0), part, context())

  case done.facts {
    [one] -> one.basis
    _ -> fact.FromClaim
  }
}

// A program can return an agent's words, so code_mode is never evidence, and a
// tool the harness does not know by name is a claim as well.
pub fn only_the_built_in_allowlist_gives_a_result_basis_test() {
  list.each(validate.evidence_tools(), fn(tool) {
    assert basis_of_tool(tool) == fact.FromResult
  })
  list.each(
    [
      "code_mode", "cap", "blob", "mcp_search", "my_extension_tool", "ask",
      "agent_wait", "Bash", "",
    ],
    fn(tool) {
      assert basis_of_tool(tool) == fact.FromClaim
    },
  )
}

pub fn the_allowlist_is_exactly_the_documented_tools_test() {
  assert validate.evidence_tools()
    == [
      "bash", "grep", "fs_read", "fs_edit", "fs_write", "job_poll",
      "working_directory",
    ]
}

fn withheld_from(blocks: List(String), quote: String) -> fact.Says {
  let message =
    support.at(1, record.Said(record.Human("principal-Alice", "Alice"), blocks))
  let item =
    support.fact_item(
      "blocker",
      "Blocked pending the owner's approval to merge",
      ["r1"],
      quote,
    )
  let done =
    validate.extract(
      answer.Extract([item], [], 0),
      support.one_part([message]),
      context(),
    )
  let assert [one] = done.facts

  one.says
}

pub fn a_withheld_blocker_quoted_from_an_attachment_has_that_author_test() {
  let attached = "Attached file:///a.txt:\n\nThe release needs CI green first."

  assert withheld_from(
      ["do the first part", attached],
      "The release needs CI green first.",
    )
    == fact.Withheld(fact.ByAttachment)
}

pub fn words_in_both_the_message_and_its_attachment_are_the_persons_test() {
  let attached = "Attached file:///a.txt:\n\nThe release needs CI green first."

  assert withheld_from(
      ["The release needs CI green first.", attached],
      "The release needs CI green first.",
    )
    == fact.Withheld(fact.ByPerson("Alice", "principal-Alice"))
}

pub fn words_only_in_what_the_person_typed_are_the_persons_test() {
  assert withheld_from(
      ["hold the release until CI is green", "Attached file:///a.txt:\n\nnotes"],
      "hold the release until CI is green",
    )
    == fact.Withheld(fact.ByPerson("Alice", "principal-Alice"))
}

pub fn an_attachment_author_is_worded_for_a_row_test() {
  assert fact.author_words(fact.ByAttachment)
    == "Material attached to a message says"
}
