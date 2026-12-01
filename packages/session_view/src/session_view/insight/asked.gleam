//// Which stored message answered an ask, decided from the stored ask and the
//// lineage's records and never from a model.
////
//// An answer reaches the agent as one user message that the daemon built from
//// the stored ask (`attention_door.deliver_then_settle`): a single text block,
//// `attention_answer.prompt_text(ask, values)`, sent under the answering
//// principal's origin to the strand that asked. The daemon then stores the same
//// values and that principal (`by`) in the ask record. This module finds the
//// message on the current lineage that is exactly that delivery, so the card
//// can say who answered and point at the record. A row credits a person with
//// the answer, so a message that is merely like an answer must never get one.
////
//// ## Which asks count
////
//// Insights read the lineage of one strand, and `of` is told which (`strand:`).
//// An ask counts only when its `header.strand` is that strand and its routing
//// is `ToOwner`. Any other ask gives no row and is in neither count:
////
//// - A sub-agent's ask was answered to the sub-agent's strand, so its answer is
////   not in this lineage and could only ever read as missing.
//// - A `ToStrand` ask is for another strand and no person answers it, so it
////   could only ever read as open.
////
//// Answers on other strands are not covered until insights read those strands.
//// Nothing here counts them, and a count of zero for them means "not read".
////
//// An ask id that more than one ask carries, on any strand, is ambiguous. The
//// ambiguity is looked for in every ask given, relevant or not, so a sub-agent's
//// ask that reuses a relevant ask's id still stops that ask being credited. A
//// relevant answered ask whose id is shared gives no row and is counted
//// unmatched once. A relevant open ask whose id is shared is counted open once.
////
//// ## What a genuine answer is
////
//// A record is the answer to an answered ask when all of these hold:
////
//// - the ask's id has the shape of an ask id (`attention.is_ask_id`);
//// - it is a user message with a human origin, and the origin's principal
////   equals the stored answer's `by` (never a display name, never empty);
//// - its stored text blocks are exactly one block. Delivery sends one text
////   block and nothing else: the prompt starts with `Answer to your ask`, so
////   skill expansion (which looks for a leading `/`) leaves it alone, and the
////   answer path attaches no image or file. A second text block is the
////   person's words or an editor's attachment, and an image is not kept in a
////   `Record` at all, so none can be told apart from a bare answer. An extra
////   block is therefore refused, and the stored answer is never credited for
////   words it did not carry;
//// - the block equals `prompt_text(ask, values)` for the stored values, byte
////   for byte.
////
//// The newest such record wins. A person can answer an ask twice (the door
//// settles the later answer), and the later message is the standing one. That
//// is a choice between messages that match what the record holds. When two
//// people answer at the same moment, the row shows what the record says, which
//// is not necessarily the last prompt the agent read.
////
//// ## What is refused
////
//// Everything else gives no row and is counted as unmatched, without saying
//// why: a look-alike, an edited body or first line, another principal, a
//// removed or never delivered answer, a message off the lineage, an agent,
//// peer or unknown origin, an ask whose id another ask shares (two records
//// cannot both be right and nothing chooses between them), and an answer the
//// ask's own questions do not allow. The last is checked with
//// `attention_answer.check` over the stored values, so a missing value, a value
//// for no question, a label that is not an option and a wrong kind are all
//// refused, and a value the prompt would word as "(no answer)" never reaches a
//// row. No row falls back to the stored answer without its message.
////
//// ## What the caller must do
////
//// - Pass the records of the same lineage claims are made from: design note
////   135's D8, `lineage(entries, leaf, known).records`, with the same
////   `record.Known` that goes to `assemble.Stored`. A human origin outside it is
////   an unknown author in the walk and so matches nothing here, and `assemble`
////   leaves out an answer whose principal is not in its `known` even when this
////   module chose it, so a different set cannot show a person the daemon does
////   not hold. `insight_entry_test` runs the whole path.
//// - Never call this when that walk was cut short (a missing parent or a loop):
////   a missing answer there would be a missing record, and `unmatched` would
////   claim to know otherwise.
//// - For a relayed session pass no human origins (D8 makes none), so nothing
////   matches and every answered ask is unmatched.
//// - Never fall back to showing the stored answer without its message.
////
//// ## The limit
////
//// The comparison is against what `prompt_text` and `check` say today. If
//// either changes its wording or bounds, answers delivered under the old rule
//// stop matching. They go missing and are counted, and they are never shown
//// wrongly. Nothing here reads the text of an old delivery in any other way.
////
//// ## Flow
////
//// `of` → `outcome` → `answered` → `delivery_of`
////
//// 1. `of` keeps the asks of this strand routed to the owner, finds the ask ids
////    that more than one ask carries, sorts the matched answers by ask id so
////    the result does not depend on the order the asks arrive in, and counts.
//// 2. `outcome` sets an open ask aside, and sends an answered one to `answered`.
//// 3. `answered` checks the id and the stored values and builds the exact
////    text. It takes the newest record that `delivery_of` accepts.

import core/attention.{type Ask, Answered, AskOpen}
import core/attention_answer
import gleam/bool
import gleam/list
import gleam/result
import gleam/set.{type Set}
import gleam/string
import session_view/insight/assemble.{type Chosen, Chosen}
import session_view/insight/record.{type Record}

/// How many asks are still waiting for an answer.
pub type Open {
  Open(asks: Int)
}

/// How many answered asks have no row. It does not say why.
pub type Unmatched {
  Unmatched(asks: Int)
}

/// What the stored asks give for one lineage.
pub type Asked {
  Asked(
    /// One answer for each matched ask, ordered by ask id.
    chosen: List(Chosen),
    open: Open,
    unmatched: Unmatched,
  )
}

/// What one ask came to.
type Outcome {
  Waiting
  Matched(Chosen)
  Missing
}

/// Chooses the answer message of each answered ask of `strand` from `records`,
/// the current lineage oldest first and the same list that claims are made
/// from. An ask of another strand, or routed to a strand, is in no count.
///
/// ## Examples
///
/// ```gleam
/// assert asked.of([], [], strand: "main")
///   == asked.Asked([], asked.Open(0), asked.Unmatched(0))
/// ```
pub fn of(
  asks: List(Ask),
  records: List(Record),
  strand strand: String,
) -> Asked {
  let shared = shared_ids(asks)
  let newest_first = list.reverse(records)
  let outcomes =
    asks
    |> list.filter(counts(_, strand))
    |> list.map(outcome(_, shared, newest_first))

  // Only a matched ask is ordered. Its id passed `attention.is_ask_id`, which
  // holds an ask id to `ask-` and ten lower-case hexadecimal digits, so every
  // id compared here is ASCII and `string.compare` orders it the same on both
  // targets. An unmatched ask's id, which may be anything a caller built, takes
  // no part.
  Asked(
    chosen: list.filter_map(outcomes, fn(one) {
      case one {
        Matched(chosen) -> Ok(chosen)
        Waiting | Missing -> Error(Nil)
      }
    })
      |> list.sort(fn(a, b) { string.compare(a.ask, b.ask) }),
    open: Open(list.count(outcomes, fn(one) { one == Waiting })),
    unmatched: Unmatched(list.count(outcomes, fn(one) { one == Missing })),
  )
}

/// Whether an ask is one this lineage can answer: it was asked on `strand` and
/// is for the owner.
fn counts(ask: Ask, strand: String) -> Bool {
  ask.header.strand == strand && ask.header.routing == attention.ToOwner
}

/// The ids that more than one of the asks carries, on any strand.
fn shared_ids(asks: List(Ask)) -> Set(String) {
  let #(_, twice) =
    list.fold(asks, #(set.new(), set.new()), fn(seen, ask) {
      let id = ask.header.id

      // An id seen before is shared.
      case set.contains(seen.0, id) {
        True -> #(seen.0, set.insert(seen.1, id))
        False -> #(set.insert(seen.0, id), seen.1)
      }
    })

  twice
}

/// What one ask came to on this lineage.
fn outcome(
  ask: Ask,
  shared: Set(String),
  newest_first: List(Record),
) -> Outcome {
  case ask.state {
    AskOpen -> Waiting
    Answered(answer:, ..) ->
      case set.contains(shared, ask.header.id) {
        True -> Missing
        False ->
          answered(ask, answer, newest_first)
          |> result.map(Matched)
          |> result.unwrap(Missing)
      }
  }
}

/// The chosen answer of an answered ask, or nothing when its id or stored
/// values cannot be checked or no record is the delivery.
fn answered(
  ask: Ask,
  answer: attention.Answer,
  newest_first: List(Record),
) -> Result(Chosen, Nil) {
  // The id names a cell and opens the prompt's first line, so it must have the
  // shape of an ask id; `sent` reads only a first line and cannot prove it.
  use <- bool.guard(
    when: !attention.is_ask_id(ask.header.id),
    return: Error(Nil),
  )

  // The stored values must be ones `check` would have admitted, one for each
  // question and no more, so the prompt below is the one that was delivered.
  use values <- result.try(
    attention_answer.check(ask, attention.answer_object(answer.values))
    |> result.replace_error(Nil),
  )

  // A value stored twice passes `check`, which reads the first; it is refused
  // here, because the stored record is then not one the daemon wrote.
  use <- bool.guard(
    when: list.length(values) != list.length(answer.values),
    return: Error(Nil),
  )
  let text = attention_answer.prompt_text(ask, values)

  use #(found, principal, name) <- result.map(
    list.find_map(newest_first, delivery_of(_, text, answer.by)),
  )

  Chosen(
    ask: ask.header.id,
    principal:,
    name:,
    question: attention_answer.question_words(ask),
    answer: attention_answer.answers_words(ask, values),
    message: found,
  )
}

/// The record's id, principal and name when it is the delivery of `text` by the
/// principal `by`.
fn delivery_of(
  one: Record,
  text: String,
  by: String,
) -> Result(#(String, String, String), Nil) {
  case one.body {
    record.Said(source: record.Human(principal:, name:), blocks:) ->
      case principal != "" && principal == by, blocks == [text] {
        True, True -> Ok(#(one.id, principal, name))
        True, False | False, True | False, False -> Error(Nil)
      }

    record.Said(..)
    | record.Responded(..)
    | record.Returned(..)
    | record.Compacted -> Error(Nil)
  }
}
