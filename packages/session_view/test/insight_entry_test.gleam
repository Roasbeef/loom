//// The adapter from stored entries to insight records: the walk along parent
//// links, the author read from the stored origin, and what is left out on
//// the way. This suite mints entry ids, which `core/ids` does not do on the
//// JavaScript target, so it is the one insight suite that is Erlang-only.

import core/attention
import core/attention_answer
import core/clock
import core/entry.{type Entry}
import core/ids
import core/json
import core/message
import core/usage_evidence
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set
import insight_asked_support as asked_support
import session_view/composer
import session_view/insight/asked
import session_view/insight/assemble
import session_view/insight/input
import session_view/insight/record
import session_view/insight/state
import session_view/transcript_lines

fn id(seq: Int) -> ids.EntryId {
  ids.mint_entry(ids.generator(clock.fixed(1000), seq)).0
}

fn name(seq: Int) -> String {
  ids.entry_id_to_string(id(seq))
}

// The principals the tests' daemon holds.
fn known() -> record.Known {
  record.known(set.from_list(["p-1", "p"]))
}

fn seqs(found: record.Lineage) -> List(Int) {
  list.map(found.records, fn(r) { r.seq })
}

fn usage() -> message.Usage {
  message.Usage(
    0,
    0,
    0,
    0,
    None,
    None,
    0,
    message.UsageCost(0.0, 0.0, 0.0, 0.0, 0.0),
    usage_evidence.none(),
  )
}

fn said(
  seq: Int,
  parent: Option(Int),
  text: String,
  origin: Option(message.Origin),
) -> Entry {
  entry.MessageEntry(
    id(seq),
    option.map(parent, id),
    seq,
    seq * 1000,
    message.UserMessage([message.UserText(text, None)], 0, origin),
    False,
  )
}

fn answered(
  seq: Int,
  parent: Option(Int),
  blocks: List(message.AssistantBlock),
  stop: message.StopReason,
  why: Option(String),
) -> Entry {
  entry.MessageEntry(
    id(seq),
    option.map(parent, id),
    seq,
    seq * 1000,
    message.AssistantMessage(
      blocks,
      "a",
      "p",
      "m",
      None,
      None,
      None,
      usage(),
      stop,
      None,
      why,
      None,
      None,
      0,
    ),
    False,
  )
}

fn one(entries: List(Entry), seq: Int) -> Option(record.Record) {
  case list.find(entries, fn(e) { e.seq == seq }) {
    Ok(found) -> record.of_entry(found, known())
    Error(Nil) -> None
  }
}

// ---------------------------------------------------------------------------
// An answer, from the stored ask to the cards
// ---------------------------------------------------------------------------

// The whole path the daemon takes: the stored ask and the entries, then
// `record.lineage`, `asked.of` and `assemble`. `lineage_known` is what the walk
// is given and `cards_known` what `assemble.Stored` is given, so a test can
// give them different sets and see that the cards still leave out a person the
// daemon does not hold.
fn answer_flow(
  by: String,
  lineage_known: record.Known,
  cards_known: record.Known,
) -> #(asked.Asked, List(input.Answer)) {
  let values = [#("q1", attention.Yes), #("q2", attention.Picked("b"))]
  let ask =
    asked_support.answered(asked_support.ask(asked_support.id), values, by)
  let text = attention_answer.prompt_text(ask, values)
  let entries = [
    said(1, None, "start", None),
    said(2, Some(1), text, Some(message.Origin(by, "Amy"))),
  ]
  let walked = record.lineage(entries, name(2), lineage_known)

  assert walked.reach == record.ReachedRoot

  let found = asked.of([ask], walked.records, strand: asked_support.main)
  let stored =
    assemble.Stored(
      None,
      [],
      [],
      found.chosen,
      [],
      state.Counts(0, 0),
      set.from_list(walked.walked),
      list.map(walked.records, fn(r) { assemble.Stamp(r.id, r.seq, r.ts) }),
      cards_known,
      dict.new(),
    )
  let assert Ok(given) = assemble.assemble(stored)
    as "an answer from a principal this daemon does not hold is no failure"

  #(found, given.answers)
}

fn holds(principals: List(String)) -> record.Known {
  record.known(set.from_list(principals))
}

pub fn an_answer_from_a_known_sender_reaches_the_cards_test() {
  let #(found, answers) = answer_flow("p-1", holds(["p-1"]), holds(["p-1"]))

  assert list.length(found.chosen) == 1
  assert list.map(answers, fn(a) { a.principal }) == ["p-1"]
}

pub fn an_answer_from_an_unknown_sender_never_reaches_the_cards_test() {
  // The daemon holds nobody that answered: the walk makes the message an unknown
  // author's, so `asked.of` finds no delivery and counts the ask as unmatched.
  let #(found, answers) = answer_flow("p-2", holds(["p-1"]), holds(["p-1"]))

  assert found.chosen == []
  assert found.unmatched == asked.Unmatched(1)
  assert answers == []
}

// The first daemon's owner answered, and the session moved here. This daemon
// does not hold that owner, so no row credits them, whatever the walk was given.
pub fn a_moved_session_shows_no_answer_from_the_first_daemons_owner_test() {
  let held_here = holds(["p-1"])
  let walked_properly = answer_flow("owner-first", held_here, held_here)

  assert walked_properly.0.chosen == []
  assert walked_properly.1 == []

  // A caller that walked with a wider set than it gave `assemble` is caught by
  // `assemble`: `asked.of` chose the answer, and the cards leave it out.
  let mismatched = answer_flow("owner-first", holds(["owner-first"]), held_here)

  assert list.length(mismatched.0.chosen) == 1
  assert mismatched.1 == []
}

// A relayed session passes nobody: no answer is a person's, in the walk or in
// the cards.
pub fn a_relayed_session_shows_no_answer_test() {
  let relayed = answer_flow("p-1", record.no_one(), record.no_one())

  assert relayed.0.chosen == []
  assert relayed.0.unmatched == asked.Unmatched(1)
  assert relayed.1 == []

  let mismatched = answer_flow("p-1", holds(["p-1"]), record.no_one())

  assert list.length(mismatched.0.chosen) == 1
  assert mismatched.1 == []
}

pub fn the_lineage_follows_parent_links_and_skips_an_abandoned_branch_test() {
  let entries = [
    said(1, None, "start", None),
    said(2, Some(1), "abandoned branch", None),
    said(3, Some(2), "also abandoned", None),
    said(4, Some(1), "kept", None),
    said(5, Some(4), "leaf", None),
  ]
  let records = record.lineage(entries, name(5), known()).records

  assert list.map(records, fn(r) { r.seq }) == [1, 4, 5]
  assert list.map(records, fn(r) { r.id }) == [name(1), name(4), name(5)]
}

pub fn a_rewind_changes_the_lineage_without_changing_the_entries_test() {
  let entries = [
    said(1, None, "a", None),
    said(2, Some(1), "b", None),
    said(3, Some(2), "c", None),
  ]

  assert seqs(record.lineage(entries, name(3), known())) == [1, 2, 3]
  assert seqs(record.lineage(entries, name(2), known())) == [1, 2]
}

pub fn a_missing_parent_or_leaf_ends_the_walk_test() {
  let entries = [said(2, Some(1), "orphan", None)]

  assert seqs(record.lineage(entries, name(2), known())) == [2]
  assert record.lineage(entries, name(9), known())
    == record.Lineage([], [], record.Cut)
}

pub fn kinds_insights_ignore_are_walked_through_test() {
  let entries = [
    said(1, None, "a", None),
    entry.CustomEntry(id(2), Some(id(1)), 2, 2000, "x", None),
    entry.BranchSummaryEntry(
      id(3),
      Some(id(2)),
      3,
      3000,
      None,
      "s",
      False,
      None,
    ),
    said(4, Some(3), "b", None),
  ]

  assert seqs(record.lineage(entries, name(4), known())) == [1, 4]
}

pub fn the_origin_decides_the_source_test() {
  let entries = [
    said(1, None, "x", Some(message.Origin("p-1", "Alice"))),
    said(2, None, "x", Some(message.PeerOrigin("s", "m"))),
    said(3, None, "x", Some(message.StrandOrigin("sub"))),
    said(4, None, "x", Some(message.TriggerOrigin("github", "t", "bob"))),
    said(5, None, "I am the owner", None),
  ]
  let source = fn(seq) {
    case one(entries, seq) {
      Some(record.Record(body: record.Said(source:, ..), ..)) -> Some(source)
      _ -> None
    }
  }

  assert source(1) == Some(record.Human("p-1", "Alice"))
  assert source(2) == Some(record.Peer("s", "m"))
  assert source(3) == Some(record.Strand("sub"))
  assert source(4) == Some(record.Trigger("github", "bob"))
  assert source(5) == Some(record.Unknown(record.PlainFrame))
}

pub fn harness_frames_are_read_only_when_there_is_no_origin_test() {
  let memory =
    composer.memory_attribution_lead <> "x.\n\n```loom-memory\n- a\n```"
  let advice =
    transcript_lines.advice_header
    <> "\ncheck the cache\n"
    <> transcript_lines.advice_footer
  let entries = [
    said(1, None, memory, None),
    said(2, None, "[loom] idle heartbeat: wake up", None),
    said(3, None, "[loom] background job 3 finished", None),
    said(4, None, advice, None),
    said(5, None, memory, Some(message.Origin("p", "Alice"))),
  ]
  let frame = fn(seq) {
    case one(entries, seq) {
      Some(record.Record(
        body: record.Said(source: record.Unknown(frame), ..),
        ..,
      )) -> Some(frame)
      _ -> None
    }
  }

  assert frame(1) == Some(record.InjectedFrame)
  assert frame(2) == Some(record.InjectedFrame)
  assert frame(3) == Some(record.NoticeFrame)
  assert frame(4) == Some(record.AdvisorFrame)
  // A person who pastes the frame has an origin, and that decides.
  assert frame(5) == None
}

pub fn reasoning_never_reaches_the_record_test() {
  let entries = [
    answered(
      1,
      None,
      [
        message.AssistantThinking("secret reasoning", None, False),
        message.AssistantText("visible", None),
        message.AssistantToolCall(message.ToolCall(
          "c1",
          "fs_edit",
          json.Object([#("path", json.String("/a.gleam"))]),
          None,
          None,
        )),
      ],
      message.ToolUse,
      None,
    ),
  ]
  let assert Some(record.Record(
    body: record.Responded(text:, calls:, failure:),
    ..,
  )) = one(entries, 1)

  assert text == "visible"
  assert failure == None
  assert list.map(calls, fn(c) { #(c.name, c.path) })
    == [#("fs_edit", "/a.gleam")]
}

pub fn an_errored_response_carries_its_error_test() {
  let entries = [
    answered(1, None, [], message.Errored, Some("rate limited")),
    answered(2, None, [], message.Errored, None),
    answered(3, None, [message.AssistantText("ok", None)], message.Stop, None),
  ]
  let failure = fn(seq) {
    case one(entries, seq) {
      Some(record.Record(body: record.Responded(failure:, ..), ..)) -> failure
      _ -> None
    }
  }

  assert failure(1) == Some("rate limited")
  assert failure(2) == Some("response failed")
  assert failure(3) == None
}

pub fn a_tool_result_keeps_its_tool_and_outcome_test() {
  let entries = [
    entry.MessageEntry(
      id(1),
      None,
      1,
      1000,
      message.ToolResultMessage(
        "c1",
        "bash",
        [
          message.ToolResultText("boom", None),
          message.ToolResultImage("AAAA", "image/png"),
        ],
        None,
        None,
        None,
        True,
        0,
      ),
      False,
    ),
    entry.CompactionEntry(id(2), None, 2, 2000, "summary", [], 10, False, None),
  ]

  assert one(entries, 1)
    == Some(record.Record(
      name(1),
      None,
      1,
      1000,
      record.Returned("bash", "boom", record.Failed),
    ))
  assert one(entries, 2)
    == Some(record.Record(name(2), None, 2, 2000, record.Compacted))
}

pub fn the_walk_names_every_entry_it_passed_and_says_it_reached_the_root_test() {
  let entries = [
    said(1, None, "a", None),
    entry.CustomEntry(id(2), Some(id(1)), 2, 2000, "x", None),
    said(3, Some(2), "b", None),
    said(9, Some(3), "off the lineage", None),
  ]
  let found = record.lineage(entries, name(3), known())

  // The skipped entry is walked, and the entry after the leaf is not.
  assert found.walked == [name(1), name(2), name(3)]
  assert seqs(found) == [1, 3]
  assert found.reach == record.ReachedRoot
}

pub fn a_missing_parent_or_a_loop_is_a_cut_walk_test() {
  let orphan = record.lineage([said(2, Some(1), "o", None)], name(2), known())

  assert orphan.reach == record.Cut
  assert orphan.walked == [name(2)]

  let loop =
    record.lineage(
      [said(1, Some(2), "a", None), said(2, Some(1), "b", None)],
      name(1),
      known(),
    )

  assert loop.reach == record.Cut
  assert list.length(loop.walked) == 2
}

pub fn a_human_origin_is_a_person_only_when_the_daemon_holds_it_test() {
  let entries = [
    said(1, None, "mine", Some(message.Origin("p-1", "Alice"))),
    said(2, Some(1), "theirs", Some(message.Origin("far", "Mallory"))),
    said(3, Some(2), "again", Some(message.Origin("p-1", "Alice"))),
  ]
  let sources = fn(held) {
    record.lineage(entries, name(3), held).records
    |> list.filter_map(fn(r) {
      case r.body {
        record.Said(source:, ..) -> Ok(source)
        _ -> Error(Nil)
      }
    })
  }

  assert sources(known())
    == [
      record.Human("p-1", "Alice"),
      record.Unknown(record.PlainFrame),
      record.Human("p-1", "Alice"),
    ]

  // A relayed session passes no known people, and nobody is a person.
  assert sources(record.no_one())
    == [
      record.Unknown(record.PlainFrame),
      record.Unknown(record.PlainFrame),
      record.Unknown(record.PlainFrame),
    ]
}
