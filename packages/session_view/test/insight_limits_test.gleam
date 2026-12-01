//// The limits that give each stored cell a worst case: links, brief line
//// controls, principals, authors and names.

import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/set
import gleam/string
import insight_support as support
import session_view/insight
import session_view/insight/answer
import session_view/insight/brief
import session_view/insight/codec
import session_view/insight/fact
import session_view/insight/record
import session_view/insight/state
import session_view/insight/validate

fn lineage() -> List(record.Record) {
  [
    support.agent(1, "I propose we fix the retry loop and rerun the suite."),
    support.result(3, "bash", "exit 0: 41 tests passed on commit abc1234"),
  ]
}

// A fact keeps at most twelve links, each once, so its cell has a worst case.
// A link that pointed nowhere is counted as before, and so is each one left
// out for being a repeat or past the twelfth.
pub fn a_fact_keeps_at_most_twelve_distinct_links_test() {
  let shown = set.from_list(support.upto(30))
  let link = fn(n) { answer.LinkItem("corrects", "f" <> int.to_string(n)) }
  let item =
    answer.FactItem(
      ..support.fact_item("event", "ok", ["r2"], "41 tests passed"),
      links: list.append(list.map(support.upto(14), link), [
        link(1),
        link(2),
        link(90),
      ]),
    )
  let done =
    validate.extract(
      answer.Extract([item], [], 0),
      support.one_part(lineage()),
      validate.Context(31, 1, shown, []),
    )
  let assert [one] = done.facts

  assert list.length(one.links) == insight.links_most
  assert list.map(one.links, fn(l) { l.to }) == support.upto(12)
  // Two past the twelfth, two repeats and one that pointed to no shown fact.
  assert done.drops.links_dropped == 5
}

// A control character that JSON writes as six bytes only lengthens what is
// stored, so a brief line that holds one is refused and counted. The controls
// with short escapes, and any other text, are kept.
pub fn a_brief_line_with_a_six_byte_control_is_refused_test() {
  let facts = [
    support.derived(
      support.stored(1, fact.Milestone, fact.FromResult, ["e1"], []),
      state.Current,
    ),
  ]
  let given = fn(text) {
    answer.Brief([answer.LineItem(text, ["f1"])], [], [], [], [], 0)
  }
  let refused = brief.check(given("a\u{1b}[31mred"), facts, [], 0, 0)
  let kept = brief.check(given("tab\there \"quoted\" \\ done"), facts, [], 0, 0)

  assert refused.brief.where == []
  assert refused.drops.line_too_long == 1
  assert list.length(kept.brief.where) == 1
  assert insight.long_escapes("\u{0}")
  assert insight.long_escapes("\u{1f}")
  assert !insight.long_escapes("\u{7f}\u{8}\u{9}\u{a}\u{c}\u{d}")
}

// A principal over the limit is never known, so no cell holds one.
pub fn a_principal_over_its_limit_is_never_known_test() {
  let fits = string.repeat("p", insight.principal_bytes)
  let over = string.repeat("p", insight.principal_bytes + 1)
  let held = record.known(set.from_list([fits, over]))

  assert record.is_known(held, fits)
  assert !record.is_known(held, over)
}

// An author over its limit is named by its kind only.
pub fn an_author_over_its_limit_loses_its_words_test() {
  let long = string.repeat("x", insight.label_bytes + 1)

  assert fact.bounded(fact.ByTool(long)) == fact.ByOther("A tool result says")
  assert fact.bounded(fact.ByOther(long)) == fact.ByOther("Another source says")
  assert fact.bounded(fact.ByPerson(string.repeat("n", 161), "p"))
    == fact.ByOther("A person wrote")
  assert fact.bounded(fact.ByPerson("n", string.repeat("p", 129)))
    == fact.ByOther("A person wrote")
  assert fact.bounded(fact.ByPerson("n", "p")) == fact.ByPerson("n", "p")
}

// The decoders hold the same limits, so a hand-edited cell cannot hold more.
pub fn the_decoders_hold_the_name_and_principal_limits_test() {
  let claim = fn(principal, name) {
    fact.Claim(1, fact.Asked, "t", principal, name, "m", "q", None, 1)
  }
  let text = fn(principal, name) {
    codec.claim_to_string(claim(principal, name))
  }

  assert codec.claim_of_string(text(string.repeat("p", 128), "n"))
    == Ok(claim(string.repeat("p", 128), "n"))
  assert codec.claim_of_string(text(string.repeat("p", 129), "n"))
    == Error(codec.TooLong("principal"))
  assert codec.claim_of_string(text("p", string.repeat("n", 161)))
    == Error(codec.TooLong("name"))
}
