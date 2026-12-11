//// What a session's primary branch holds right now, read from its store for
//// one wake of the insights machine (protocol-change/135, sections 3 and
//// 10b).
////
//// ## Flow
////
//// `read` → `walked` → `principals` → `bounded` → `record.lineage`
////
//// 1. `read` walks the primary strand's branch from its leaf, first knowing
////    nobody, which is enough to tell whether the walk reached the root.
//// 2. `principals` collects every principal a card could name: the human
////    origins on the branch, the stored claims, the authors of withheld facts
////    and the answered asks.
//// 3. `bounded` refuses a session that names more principals than one read
////    may ask about.
//// 4. The daemon is asked which of them it holds, and the branch is walked
////    again knowing them, so only a principal this daemon holds is a person.
////
//// A walk that does not reach the root is `Cut`, which is not a branch: the
//// caller extracts nothing, writes nothing and raises no counter, and a later
//// whole walk recovers by itself (section 3).
////
//// The whole branch is held in the memory of the process that reads it. The
//// machine runs each wake in a task of its own, so that memory goes when the
//// wake ends.

import client/session_insight/host
import client/session_insight/store.{type Cells}
import core/attention
import core/entry.{type Entry}
import core/ids
import core/message
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/set.{type Set}
import session/session.{type Session}
import session_view/insight/fact
import session_view/insight/record.{type Known, type Record}
import storage/storage

/// A branch read whole.
pub type Branch {
  Branch(
    /// The leaf entry, or `""` for a strand with no entry.
    leaf: String,
    /// The records, oldest first.
    records: List(Record),
    /// Every entry id the walk passed.
    walked: Set(String),
    /// The principals this daemon holds.
    known: Known,
  )
}

/// Why there is no branch.
pub type Unread {
  /// The walk stopped at a missing parent or a loop.
  Cut

  /// The store did not answer, or the daemon could not say who it knows.
  Failed

  /// The session names more principals than one read may ask about.
  Crowded(count: Int)
}

/// Reads the primary strand's branch. `senders` is the daemon's answer to
/// which principals it holds, and `asks` the stored asks.
///
/// ## Examples
///
/// ```gleam
/// // survey.read(session, cells, asks, senders)
/// ```
pub fn read(
  session: Session,
  cells: Cells,
  asks: List(attention.Ask),
  senders: fn(List(String)) -> Result(Known, Nil),
) -> Result(Branch, Unread) {
  use found <- result.try(
    session.strand_leaf(session, "main") |> result.replace_error(Failed),
  )

  // A strand with no entry is an empty, whole branch.
  case option.then(found, fn(cell) { cell.value }) {
    None -> Ok(Branch("", [], set.new(), record.no_one()))
    Some(leaf) -> walked(session, leaf, cells, asks, senders)
  }
}

/// The branch below a leaf, walked twice: once to find who it names, and once
/// knowing them.
fn walked(
  session: Session,
  leaf: ids.EntryId,
  cells: Cells,
  asks: List(attention.Ask),
  senders: fn(List(String)) -> Result(Known, Nil),
) -> Result(Branch, Unread) {
  use entries <- result.try(
    storage.scan_branch(session.store, storage.branch_scan(from: leaf))
    |> result.replace_error(Failed),
  )
  let tip = ids.entry_id_to_string(leaf)

  // Knowing nobody is enough to tell whether the walk is whole.
  case record.lineage(entries, tip, record.no_one()).reach {
    record.Cut -> Error(Cut)
    record.ReachedRoot -> {
      use named <- result.try(bounded(principals(entries, cells, asks)))
      use known <- result.map(senders(named) |> result.replace_error(Failed))
      let whole = record.lineage(entries, tip, known)

      Branch(tip, whole.records, set.from_list(whole.walked), known)
    }
  }
}

/// The principals, when they are few enough for one read to ask about. The
/// read fails rather than asking about some of them, because the rest would be
/// drawn as unknown people.
fn bounded(named: List(String)) -> Result(List(String), Unread) {
  case list.drop(named, host.senders_most) {
    [] -> Ok(named)
    [_, ..] -> Error(Crowded(list.length(named)))
  }
}

/// Every principal a card or a request could name, once each.
fn principals(
  entries: List(Entry),
  cells: Cells,
  asks: List(attention.Ask),
) -> List(String) {
  let written = list.filter_map(entries, origin_principal)
  let claimed = list.map(cells.claims, fn(claim) { claim.principal })
  let quoted = list.filter_map(cells.facts, author_principal)
  let answered = list.filter_map(asks, answer_principal)

  list.flatten([written, claimed, quoted, answered]) |> list.unique
}

/// The principal of a message a person sent.
fn origin_principal(held: Entry) -> Result(String, Nil) {
  case held {
    entry.MessageEntry(
      message: message.UserMessage(
        origin: Some(message.Origin(principal:, ..)),
        ..,
      ),
      ..,
    ) -> Ok(principal)
    entry.MessageEntry(..)
    | entry.CompactionEntry(..)
    | entry.BranchSummaryEntry(..)
    | entry.CustomEntry(..) -> Error(Nil)
  }
}

/// The principal a withheld fact quotes.
fn author_principal(held: fact.Fact) -> Result(String, Nil) {
  case held.says {
    fact.Withheld(author: fact.ByPerson(principal:, ..)) -> Ok(principal)
    fact.Withheld(..) | fact.Says(..) -> Error(Nil)
  }
}

/// The principal who answered an ask.
fn answer_principal(ask: attention.Ask) -> Result(String, Nil) {
  case ask.state {
    attention.Answered(answer:, ..) -> Ok(answer.by)
    attention.AskOpen -> Error(Nil)
  }
}
