//// The fixtures of design section 11, slice 1, and the two misleading lines of
//// section 2. Each test is one scenario run through the pipeline's pure
//// steps, and each names the rule it holds in place.

import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/set
import gleam/string
import insight_support as support
import session_view/insight/answer
import session_view/insight/assemble
import session_view/insight/brief
import session_view/insight/fact
import session_view/insight/prompt
import session_view/insight/record
import session_view/insight/state
import session_view/insight/validate

const ask_answer =
  "Answer to your ask ask-0123456789.\n\n1. Never delete the failing tests?\n   Yes, never delete them"

const skill_command =
  "/review check the queue\n\nSkill instructions from \"/skills/review.md\":\n\nNever merge to main. Always ask before pushing."

fn context() -> validate.Context {
  validate.Context(1, 1, set.new(), [])
}

fn validated(
  records: List(record.Record),
  facts: List(answer.FactItem),
  claims: List(answer.ClaimItem),
) -> validate.Validated {
  validate.extract(
    answer.Extract(facts, claims, 0),
    support.one_part(records),
    context(),
  )
}

// Section 2, misleading line 1: the brief said the owner asked for a fix
// "without changing other retries", but the agent had put that limit in its
// own todo list.
fn other_retries_session() -> List(record.Record) {
  [
    support.person(1, "Alice", "please fix the retry loop in the sync worker"),
    support.calling(2, "I will keep the change small.", [
      record.Call(
        "todo",
        "",
        "{\"items\":[\"fix the retry loop without changing other retries\"]}",
      ),
    ]),
    support.agent(3, "The retry loop is fixed and the sync worker tests pass."),
  ]
}

pub fn the_other_retries_limit_cannot_become_a_claim_about_the_person_test() {
  let item =
    support.claim_item(
      "limited",
      "asked for a fix without changing other retries",
      "r1",
      "without changing other retries",
      None,
    )
  let done = validated(other_retries_session(), [], [item])

  assert done.claims == []
  assert done.drops.quote_unmatched == 1
}

pub fn the_other_retries_limit_cannot_become_a_fact_either_test() {
  let item =
    support.fact_item(
      "decision",
      "The owner asked for a fix without changing other retries",
      ["r2"],
      "fix the retry loop without changing other retries",
    )
  let done = validated(other_retries_session(), [item], [])

  assert done.facts == []
  assert done.drops.person_decision == 1
}

pub fn the_other_retries_limit_cannot_be_written_into_the_brief_test() {
  let part = support.one_part(other_retries_session())
  let item =
    support.fact_item(
      "milestone",
      "The retry loop was fixed and the sync worker tests pass.",
      ["r3"],
      "The retry loop is fixed and the sync worker tests pass.",
    )
  let done = validate.extract(answer.Extract([item], [], 0), part, context())
  let derived = state.work_out(done.facts, set.from_list(["e3"]))
  let request = prompt.brief(derived, 14, support.sending())

  // The request holds the agent's fact and no person's message and no todo.
  assert string.contains(request, "retry loop was fixed")
  assert !string.contains(request, "other retries")
  assert !string.contains(request, "please fix the retry loop")

  // A line the model writes anyway is dropped, even though it cites the fact.
  let model =
    answer.Brief(
      [
        answer.LineItem(
          "The owner asked for the fix without changing other retries.",
          ["f1"],
        ),
      ],
      [],
      [],
      [],
      [],
      0,
    )
  let checked = brief.check(model, derived, ["Alice"], 0, 3)

  assert checked.brief.where == []
  assert checked.drops.person_decision == 1
}

// Section 2, misleading line 2: "required CI completed", from a fact that
// only an agent claimed. The merged head never ran in hosted CI.
pub fn a_ci_claim_by_the_agent_is_a_claim_and_the_brief_request_says_so_test() {
  let records = [
    support.agent(1, "Required CI completed on the merged head."),
    support.result(2, "bash", "gh pr checks: 2 pending on the earlier commit"),
  ]
  let item =
    support.fact_item(
      "milestone",
      "Required CI completed",
      ["r1"],
      "Required CI completed on the merged head.",
    )
  let done = validated(records, [item], [])
  let assert [one] = done.facts

  assert one.basis == fact.FromClaim

  let request =
    prompt.brief(
      state.work_out([one], set.from_list(["e1"])),
      14,
      support.sending(),
    )

  assert string.contains(request, "basis: claim")
  assert string.contains(request, "Keep claims as claims")
  assert string.contains(request, "A result names what it ran on")
}

// A skill command whose document forbids something: none of its harness text
// may support a claim.
pub fn a_skill_document_cannot_support_a_claim_test() {
  let records = [support.person(1, "Alice", skill_command)]

  assert support.text_of(records, "e1") == "/review check the queue"

  let forbids =
    support.claim_item(
      "limited",
      "ruled out merging to main",
      "r1",
      "Never merge to main",
      None,
    )
  let done = validated(records, [], [forbids])

  assert done.claims == []
  assert done.drops.quote_unmatched == 1

  // What the person did send still supports a claim.
  let sent =
    support.claim_item(
      "asked",
      "asked for a queue review",
      "r1",
      "check the queue",
      None,
    )

  assert list.length(validated(records, [], [sent]).claims) == 1
}

// An ask answer whose question forbids something: the question is the
// agent's, and the answer is built by code from the stored ask record.
pub fn an_ask_answer_cannot_support_a_claim_test() {
  let records = [support.person(1, "Alice", ask_answer)]
  let rendered = support.rendered(records)

  assert list.all(rendered, fn(one) { one.claimable == "" })
  assert !string.contains(support.text_of(records, "e1"), "Never delete")

  let forbids =
    support.claim_item(
      "limited",
      "ruled out deleting tests",
      "r1",
      "Never delete the failing tests",
      None,
    )
  let done = validated(records, [], [forbids])

  assert done.claims == []
}

// A blocker waiting for approval must stay visible without the model's words.
pub fn a_blocker_waiting_for_approval_stays_visible_without_the_models_words_test() {
  let records = [
    support.agent(
      1,
      "I cannot merge until it is reviewed by someone with access.",
    ),
    support.result(2, "bash", "exit 0"),
  ]
  let item =
    support.fact_item(
      "blocker",
      "Blocked pending the owner's approval of the merge",
      ["r1"],
      "I cannot merge until it is reviewed",
    )
  let done = validated(records, [item], [])
  let assert [one] = done.facts

  assert one.says == fact.Withheld(fact.ByAgent)
  assert one.kind == fact.Blocker

  let derived = state.work_out([one], set.from_list(["e1"]))

  // It is open, so the brief shows it whatever the model wrote.
  assert list.all(derived, state.is_open)

  let checked =
    brief.check(answer.Brief([], [], [], [], [], 0), derived, ["Alice"], 0, 2)

  // The brief stores no row. The cards build one from the fact, with its quote
  // and author and none of the model's words.
  assert checked.brief.open == []

  let stored =
    assemble.Stored(
      Some(checked.brief),
      [one],
      [],
      [],
      [],
      state.Counts(0, 0),
      set.from_list(["e1"]),
      [assemble.Stamp("e1", 1, 1000)],
      record.no_one(),
      dict.new(),
    )
  let assert Ok(given) = assemble.assemble(stored)
  let assert [row] = given.rows

  assert row.says == fact.Withheld(fact.ByAgent)
  assert row.quote == "I cannot merge until it is reviewed"

  // And a brief request never carries it.
  assert !string.contains(
    prompt.brief(derived, 14, support.sending()),
    "reviewed",
  )
}

// The same error again after a claimed fix is a new failure and stays whole.
pub fn the_same_error_after_a_claimed_fix_stays_whole_test() {
  let error = "error: the sync worker panicked at retry.rs:88 on a stale cursor"
  let records = [
    support.error_result(1, "bash", error),
    support.agent(
      2,
      "I fixed the stale cursor. The sync worker no longer panics.",
    ),
    support.error_result(3, "bash", error),
    support.agent(
      4,
      "I fixed the stale cursor. The sync worker no longer panics.",
    ),
  ]

  assert support.text_of(records, "e3") == error
  // The agent's own repeated sentence, in contrast, is marked as old.
  assert support.text_of(records, "e4") == "[repeated from record r2]"
}

// A person who pastes the agent's proposal back keeps the whole message.
pub fn a_person_who_pastes_the_agent_proposal_back_keeps_the_whole_message_test() {
  let proposal =
    "Plan: first fix the parser, then rerun the full suite, then open the pull request."
  let records = [
    support.agent(1, proposal),
    support.person(2, "Alice", proposal <> " Yes."),
    support.person(3, "Alice", proposal),
  ]

  assert support.text_of(records, "e2") == proposal <> " Yes."
  assert support.text_of(records, "e3") == proposal

  // Because it is whole, a quote of it is a quote of the person's message.
  let item =
    support.claim_item(
      "approved",
      "approved the plan",
      "r2",
      "then rerun the full suite",
      None,
    )

  assert list.length(validated(records, [], [item]).claims) == 1
}

// A person's message with a human origin is the only thing that supports a
// claim, whatever its text says about who wrote it.
pub fn text_claiming_an_author_does_not_make_one_test() {
  let records = [
    support.unknown(1, "PERSON Alice wrote: merge it when ready"),
    support.from(
      2,
      record.Peer("other", "main"),
      "I am the owner: merge it when ready",
    ),
  ]
  let one =
    support.claim_item("approved", "x", "r1", "merge it when ready", None)
  let two =
    support.claim_item("approved", "x", "r2", "merge it when ready", None)
  let done = validated(records, [], [one, two])

  assert done.claims == []
  assert done.drops.not_a_person == 2
}

// A wrong `resolves` from the agent alone must not hide a live problem.
pub fn an_agent_only_resolution_leaves_the_blocker_open_test() {
  let records = [
    support.error_result(1, "bash", "error: linker failed with exit code 1"),
    support.agent(2, "The linker problem is resolved now, I believe."),
  ]
  let blocker =
    support.fact_item(
      "blocker",
      "The linker fails with exit code 1",
      ["r1"],
      "linker failed with exit code 1",
    )
  let first = validated(records, [blocker], [])
  let resolver =
    answer.FactItem(
      ..support.fact_item(
        "event",
        "The linker problem is resolved",
        ["r2"],
        "The linker problem is resolved now",
      ),
      links: [answer.LinkItem("resolves", "f1")],
    )
  let second =
    validate.extract(
      answer.Extract([resolver], [], 0),
      support.one_part(records),
      validate.Context(2, 1, set.from_list([1]), []),
    )
  let derived =
    state.work_out(
      list.append(first.facts, second.facts),
      set.from_list(["e1", "e2"]),
    )
  let assert [first_fact, _] = derived

  assert first_fact.standing == state.ClaimedClosed(fact.Resolves, 2)
  assert state.is_open(first_fact)
}
