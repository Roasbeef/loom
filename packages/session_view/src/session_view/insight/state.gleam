//// What is still true: state worked out from facts and their links, and the
//// counts the harness keeps for itself.
////
//// Facts are never edited, so "is this blocker still open" is a question
//// about later facts. State is a pure function of the facts on the current
//// lineage, in their order. A fact is current unless a later fact links to it,
//// and the latest link decides. A fact whose cited records are not all on the
//// lineage takes no part, and neither do its links, so a rewind brings back
//// the earlier state without deleting anything.
////
//// Links are model output, and a wrong `resolves` could hide a live problem.
//// A link therefore closes a blocker or a caveat only when the newer fact's
//// basis is a tool result. A newer fact that only an agent says is closed
//// stays visible as open, marked as claimed.
////
//// ## Flow
////
//// `work_out` → `standing_after` / `shown_for_request` / `not_rechecked`
////
//// 1. `work_out` keeps the facts on the lineage, and folds their links in
////    order.
//// 2. `shown_for_request` picks which live facts the next extraction request
////    shows the model, and `not_rechecked` records the live facts it left
////    out, with the time they were last shown.
//// 3. `counts` is separate: it reads the records and counts failed responses
////    and the "continue" a person sent straight after one. No model writes
////    these.

import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/set.{type Set}
import gleam/string
import session_view/insight
import session_view/insight/fact.{type Fact, type Rel}
import session_view/insight/record.{type Record}
import session_view/insight/sent

/// Whether a fact still stands.
pub type Standing {
  /// No later fact on the lineage links to it.
  Current

  /// A later fact whose basis is a tool result closed it.
  Closed(rel: Rel, by: Int)

  /// A later fact that only an agent says closes it. A blocker or caveat in
  /// this standing is still shown as open, with the later fact beside it.
  ClaimedClosed(rel: Rel, by: Int)

  /// A blocker or caveat that the fact `by` settled, and a later fact
  /// `corrected_by` corrected. It is open again, and its words must say that
  /// what settled it was later corrected. It is not `ClaimedClosed`, which says
  /// an agent's word has not been checked, because here the settler is known
  /// to have been wrong.
  Reopened(rel: Rel, by: Int, corrected_by: Int)
}

/// A fact and its standing on the current lineage.
pub type Derived {
  Derived(fact: Fact, standing: Standing)
}

/// A live fact that the extraction request no longer shows.
pub type Unseen {
  Unseen(
    /// The fact's number.
    fact: Int,
    /// When the fact was last shown to the model, in Unix milliseconds.
    since: Int,
  )
}

/// What the harness counted from the records.
pub type Counts {
  Counts(
    /// Assistant responses that stopped with an error.
    failed_responses: Int,
    /// Times a person sent only "continue" or a like word straight after one.
    continues_after_failure: Int,
  )
}

/// Works out each fact's standing. `lineage` holds the entry ids of the
/// current lineage. A fact is considered only when every record it cites is
/// on it. The result is in fact order.
///
/// ## Examples
///
/// ```gleam
/// assert state.work_out([], set.new()) == []
/// ```
pub fn work_out(facts: List(Fact), lineage: Set(String)) -> List(Derived) {
  let on_lineage =
    facts
    |> list.filter(fn(one) { list.all(one.cites, set.contains(lineage, _)) })
    |> list.sort(fn(a, b) { int.compare(a.n, b.n) })
  let by_number =
    list.fold(on_lineage, dict.new(), fn(table, one) {
      dict.insert(table, one.n, one)
    })
  let standings =
    list.fold(on_lineage, dict.new(), fn(table, later) {
      fold_links(table, later, by_number)
    })

  let corrected = corrections(on_lineage, by_number)

  list.map(on_lineage, fn(one) {
    // A fact nothing links to is current.
    let standing = case dict.get(standings, one.n) {
      Ok(found) -> found
      Error(Nil) -> Current
    }

    Derived(one, reopened(one, standing, corrected))
  })
}

/// For each fact that some fact on the lineage `corrects`, the newest such
/// corrector. It is read from the links alone, whatever the corrector's basis
/// and whatever happened to the corrector since, so it does not depend on the
/// order the facts arrive in.
fn corrections(
  on_lineage: List(Fact),
  by_number: Dict(Int, Fact),
) -> Dict(Int, Int) {
  list.fold(on_lineage, dict.new(), fn(table, later) {
    list.fold(later.links, table, fn(table, link) {
      case link.rel, link.to < later.n, dict.has_key(by_number, link.to) {
        fact.Corrects, True, True -> dict.insert(table, link.to, later.n)
        _, _, _ -> table
      }
    })
  })
}

/// A blocker or caveat whose settling fact was later corrected is open again.
/// Only a correction does this, and a correction of the correction does not
/// close it: the corrected settler stays corrected. A new direct link to the
/// blocker from a fact nobody corrected closes it by the normal rule.
fn reopened(
  one: Fact,
  standing: Standing,
  corrected: Dict(Int, Int),
) -> Standing {
  case fact.must_stay_visible(one.kind), standing {
    True, Closed(rel:, by:) | True, ClaimedClosed(rel:, by:) ->
      case dict.get(corrected, by) {
        Ok(corrector) -> Reopened(rel, by, corrector)
        Error(Nil) -> standing
      }
    _, _ -> standing
  }
}

/// Applies the links of one fact. A link counts only when it points to an
/// earlier fact that is on the lineage.
fn fold_links(
  table: Dict(Int, Standing),
  later: Fact,
  by_number: Dict(Int, Fact),
) -> Dict(Int, Standing) {
  list.fold(later.links, table, fn(table, link) {
    case link.to < later.n, dict.get(by_number, link.to) {
      True, Ok(target) ->
        dict.insert(table, link.to, standing_after(target, later, link.rel))
      _, _ -> table
    }
  })
}

/// The standing a link gives its target. A blocker or caveat closes only on a
/// fact whose basis is a tool result.
///
/// ## Examples
///
/// ```gleam
/// // A claim-based `resolves` of a blocker gives `ClaimedClosed`.
/// ```
pub fn standing_after(target: Fact, later: Fact, rel: Rel) -> Standing {
  case fact.must_stay_visible(target.kind), later.basis {
    True, fact.FromClaim -> ClaimedClosed(rel, later.n)
    _, _ -> Closed(rel, later.n)
  }
}

/// Whether a fact is live: nothing has closed it, or something only claims to.
///
/// ## Examples
///
/// ```gleam
/// // state.is_live(Derived(any_fact, state.Current)) == True
/// ```
pub fn is_live(derived: Derived) -> Bool {
  case derived.standing {
    Current | ClaimedClosed(..) | Reopened(..) -> True
    Closed(..) -> False
  }
}

/// Whether a fact is an open blocker or caveat, which must always be visible.
///
/// ## Examples
///
/// ```gleam
/// // A live blocker is open. A live milestone is not.
/// ```
pub fn is_open(derived: Derived) -> Bool {
  is_live(derived) && fact.must_stay_visible(derived.fact.kind)
}

/// The live facts an extraction request shows: the newest 60 open blockers
/// and caveats, then the newest 15 of the other live facts, in fact order. A
/// link can only point to a fact the request showed.
///
/// ## Examples
///
/// ```gleam
/// assert state.shown_for_request([]) == []
/// ```
pub fn shown_for_request(derived: List(Derived)) -> List(Derived) {
  let live = list.filter(derived, is_live)
  let #(open, other) = list.partition(live, is_open)

  list.append(
    newest(open, insight.shown_open),
    newest(other, insight.shown_other),
  )
  |> list.sort(fn(a, b) { int.compare(a.fact.n, b.fact.n) })
}

/// The newest `count` facts of a list in fact order.
fn newest(derived: List(Derived), count: Int) -> List(Derived) {
  derived
  |> list.reverse
  |> list.take(count)
}

/// Which live facts the next request leaves out, and since when. A fact left
/// out keeps the time it was first left out. `last_at` is the time covered by
/// the newest finished request, which showed it. A fact that is shown again,
/// or is no longer live, leaves the list.
///
/// ## Examples
///
/// ```gleam
/// assert state.not_rechecked([], [], [], 5) == []
/// ```
pub fn not_rechecked(
  derived: List(Derived),
  shown: List(Derived),
  previous: List(Unseen),
  last_at: Int,
) -> List(Unseen) {
  let shown_numbers = list.map(shown, fn(one) { one.fact.n })

  derived
  |> list.filter(is_live)
  |> list.filter(fn(one) { !list.contains(shown_numbers, one.fact.n) })
  |> list.map(fn(one) {
    case list.find(previous, fn(old) { old.fact == one.fact.n }) {
      Ok(old) -> old
      Error(Nil) -> Unseen(one.fact.n, last_at)
    }
  })
}

/// The harness's own counts from a lineage, oldest first. A "continue" counts
/// when it is the whole of a person's message and no other response or person
/// message came between it and the failed response.
///
/// ## Examples
///
/// ```gleam
/// assert state.counts([]) == state.Counts(0, 0)
/// ```
pub fn counts(records: List(Record)) -> Counts {
  let #(found, _) =
    list.fold(records, #(Counts(0, 0), Calm), fn(state, one) {
      count_one(state.0, state.1, one)
    })

  found
}

// What the last response or person message was, as far as a "continue" cares.
type After {
  Calm
  AfterFailure
}

/// Folds one record into the counts. A failed response arms the count of a
/// "continue". Any other response, or any person's message, disarms it.
fn count_one(counts: Counts, after: After, one: Record) -> #(Counts, After) {
  case one.body {
    record.Responded(failure: Some(_), ..) -> #(
      Counts(..counts, failed_responses: counts.failed_responses + 1),
      AfterFailure,
    )
    record.Responded(failure: None, ..) -> #(counts, Calm)
    record.Said(source: record.Human(..), blocks:) ->
      case after, continues(blocks) {
        AfterFailure, True -> #(
          Counts(
            ..counts,
            continues_after_failure: counts.continues_after_failure + 1,
          ),
          Calm,
        )
        _, _ -> #(counts, Calm)
      }
    record.Said(..) | record.Returned(..) | record.Compacted -> #(counts, after)
  }
}

/// Whether a person's message is a request to continue: the web's retry text,
/// which it sends under the person's name, or a bare continue word.
fn continues(blocks: List(String)) -> Bool {
  case sent.of_blocks(blocks) {
    sent.FixedText(sent.RetryRequest) -> True
    sent.Words(text) -> is_continue(text)
    sent.AskAnswer
    | sent.FixedText(sent.ReviewVerdict)
    | sent.ReviewPrompt(..) -> False
  }
}

/// Whether a person's text is only a request to continue.
///
/// ## Examples
///
/// ```gleam
/// assert state.is_continue("ok, continue")
/// ```
///
/// ```gleam
/// assert !state.is_continue("continue with the other plan")
/// ```
pub fn is_continue(text: String) -> Bool {
  let shown =
    sent.words(sent.of_text(text))
    |> string.lowercase
    |> string.trim
    |> trim_end_marks
    |> without_ok

  list.contains(continue_words, shown)
}

// The whole messages that mean "go on".
const continue_words = ["continue", "resume", "keep going", "retry", "try again"]

/// Removes a leading "ok", with or without a comma.
fn without_ok(text: String) -> String {
  case text {
    "ok," <> rest | "ok " <> rest -> string.trim(rest)
    _ -> text
  }
}

/// Removes the trailing marks a person puts after the words.
fn trim_end_marks(text: String) -> String {
  case
    string.ends_with(text, ".")
    || string.ends_with(text, "!")
    || string.ends_with(text, " ")
  {
    True -> trim_end_marks(string.drop_end(text, 1))
    False -> text
  }
}
