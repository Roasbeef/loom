//// What a project's router remembers for the owner, and the settings it has
//// proposed to them (protocol-change/147).
////
//// Both are host records and not engine events, because no rule of the engine
//// reads them: a note is text the router reads before it decides, and a proposal
//// changes nothing until the owner approves it. This module is the value the
//// actor folds the records into, and the limits on what may be added.
////
//// A note rests on a post of the owner's. The router reads what strangers write,
//// and a note is read again in every later turn, so a note that a stranger could
//// cause would outlive the message that caused it. The host copies the post's
//// words beside the router's, as it does for a worker, so that a later turn and
//// the owner can both see what was really said.
////
//// A proposal needs no post, because the owner answers it with a click and reads
//// the present value beside the new one. Only settings about how the project's
//// own work is done can be proposed. What decides who is listened to, what leaves
//// the machine and which paths a worker may not change is `never`, so a question
//// that a stranger shaped can't ask for it.
////
//// ## Flow
////
//// `keepable` / `proposable` → a record → `with` → `records`
////
//// 1. `keepable` and `proposable` say whether a new entry fits.
//// 2. The actor writes the record and folds it with `with`, and a replay folds
////    the same records again.
//// 3. `records` gives a compaction the fewest records that fold to the same
////    notebook.

import client/project_overrides
import client/project_records.{type Record}
import gleam/int
import gleam/list
import gleam/result
import gleam/string

/// The most notes a project keeps. They are read before every decision.
pub const max_notes = 40

/// The most proposals that wait for the owner at once.
pub const max_open = 5

/// The most declined proposals that are remembered, so that they are not made
/// again.
pub const max_declined = 20

/// The most characters of the owner's post that are copied beside a note.
pub const max_said = 2000

/// Something the router keeps in mind because the owner said it.
pub type Note {
  Note(
    /// The note's id, which `projects.drop_note` takes.
    id: String,
    /// The router's words.
    text: String,
    /// The post it rests on.
    post: String,
    /// What the owner wrote there, cut at `max_said`.
    said: String,
    /// When it was kept, in milliseconds since the epoch.
    at_ms: Int,
  )
}

/// A value the router proposes for one of the project's settings.
pub type Proposal {
  Proposal(
    /// The proposal's id, which `projects.settle_proposal` takes.
    id: String,
    /// The setting.
    key: project_overrides.Key,
    /// The proposed value, in the words the setting is written in.
    values: List(String),
    /// The router's reason.
    reason: String,
    /// When it was made, in milliseconds since the epoch.
    at_ms: Int,
  )
}

/// Everything kept, each list oldest first.
pub type Notebook {
  Notebook(
    /// The notes.
    notes: List(Note),
    /// The proposals that wait for the owner, at most one for a setting.
    open: List(Proposal),
    /// The newest proposals the owner declined.
    declined: List(Proposal),
  )
}

/// A notebook with nothing in it.
///
/// ## Examples
///
/// ```gleam
/// assert project_notebook.empty.notes == []
/// ```
pub const empty = Notebook(notes: [], open: [], declined: [])

/// The settings a router may propose: how the project's work is done, and no
/// more. The rest decide what a stranger can reach, so they stay the owner's to
/// think of.
pub const proposable_keys = [
  project_overrides.CheckKey,
  project_overrides.SetupKey,
  project_overrides.MaxWorkersKey,
]

/// Whether one more note fits, or why not.
///
/// ## Examples
///
/// ```gleam
/// assert project_notebook.keepable(project_notebook.empty) == Ok(Nil)
/// ```
pub fn keepable(book: Notebook) -> Result(Nil, String) {
  case list.length(book.notes) < max_notes {
    True -> Ok(Nil)
    False ->
      Error(
        "the project keeps at most "
        <> int.to_string(max_notes)
        <> " notes; drop one that no longer holds",
      )
  }
}

/// The setting and its checked value, or why this can't be proposed. `held` says
/// whether the project already has the value.
///
/// ## Examples
///
/// ```gleam
/// // project_notebook.proposable(book, "max_workers", "6", fn(_) { False })
/// // -> Ok(#(project_overrides.MaxWorkersKey, ["6"]))
/// ```
pub fn proposable(
  book: Notebook,
  word: String,
  value: String,
  held: fn(project_overrides.Override) -> Bool,
) -> Result(#(project_overrides.Key, List(String)), String) {
  let words = list.map(proposable_keys, project_overrides.key_word)
  use key <- result.try(
    list.find(proposable_keys, fn(key) {
      project_overrides.key_word(key) == word
    })
    |> result.map_error(fn(_) {
      "only these settings can be proposed: " <> string.join(words, ", ")
    }),
  )

  // The value is checked as the owner's own change is, so a card can't offer
  // one that approving would refuse.
  use override <- result.try(project_overrides.parse(key, [value]))
  let #(_, values) = project_overrides.words(override)
  let same = fn(each: Proposal) { each.key == key && each.values == values }
  let others = list.filter(book.open, fn(each) { each.key != key })

  // Each refusal says what the router can do instead, if anything.
  case
    held(override),
    list.any(book.open, same),
    list.any(book.declined, same),
    list.length(others) < max_open
  {
    True, _, _, _ -> Error("the project already has that value")
    False, True, _, _ -> Error("that is already waiting for the owner")
    False, False, True, _ ->
      Error(
        "the owner declined that; if something has changed since, tell them "
        <> "with `say`",
      )
    False, False, False, False ->
      Error("too many proposals are waiting for the owner")
    False, False, False, True -> Ok(#(key, values))
  }
}

/// The notebook after a record. A record that names nothing in it, or a setting
/// this build does not know, changes nothing: it is history, and must not stop a
/// project from starting.
///
/// ## Examples
///
/// ```gleam
/// // project_notebook.with(book, project_records.NoteDropped("m-7", "owner")).notes
/// // no longer holds `m-7`
/// ```
pub fn with(book: Notebook, written: Record) -> Notebook {
  case written {
    project_records.NoteKept(id:, text:, post:, said:, at_ms:) ->
      Notebook(
        ..book,
        notes: list.append(book.notes, [Note(id:, text:, post:, said:, at_ms:)]),
      )
    project_records.NoteDropped(id:, by: _) ->
      Notebook(
        ..book,
        notes: list.filter(book.notes, fn(note) { note.id != id }),
      )
    project_records.SettingProposed(id:, key:, values:, reason:, at_ms:) ->
      case project_overrides.key_from_word(key) {
        Error(_) -> book

        // A new value for a setting takes the place of the one that waits, so
        // the owner never has two cards that undo each other.
        Ok(key) ->
          Notebook(
            ..book,
            open: list.filter(book.open, fn(each) { each.key != key })
              |> list.append([Proposal(id:, key:, values:, reason:, at_ms:)]),
          )
      }
    project_records.ProposalSettled(id:, ruling:, by: _, at_ms: _) ->
      settled(book, id, ruling)
    _ -> book
  }
}

/// Takes a proposal off the waiting list, and remembers one that was declined.
fn settled(
  book: Notebook,
  id: String,
  ruling: project_records.ProposalRuling,
) -> Notebook {
  let #(found, rest) = list.partition(book.open, fn(each) { each.id == id })
  let refused = list.append(book.declined, found)
  let over = list.length(refused) - max_declined

  // An approved value is the setting now, and may be proposed again after the
  // owner changes it.
  case ruling {
    project_records.Approve -> Notebook(..book, open: rest)
    project_records.Decline ->
      Notebook(
        ..book,
        open: rest,
        declined: list.drop(refused, int.max(over, 0)),
      )
  }
}

/// The records a compaction keeps: folded in order over an empty notebook they
/// give this one.
///
/// ## Examples
///
/// ```gleam
/// assert project_notebook.records(project_notebook.empty) == []
/// ```
pub fn records(book: Notebook) -> List(Record) {
  let notes =
    list.map(book.notes, fn(note) {
      project_records.NoteKept(
        id: note.id,
        text: note.text,
        post: note.post,
        said: note.said,
        at_ms: note.at_ms,
      )
    })

  // A declined proposal is one that was made and then settled. They come before
  // the open ones, which would otherwise be replaced by an older one for the
  // same setting.
  let declined =
    list.flat_map(book.declined, fn(each) {
      [
        proposed(each),
        project_records.ProposalSettled(
          id: each.id,
          ruling: project_records.Decline,
          by: "owner",
          at_ms: each.at_ms,
        ),
      ]
    })

  list.flatten([notes, declined, list.map(book.open, proposed)])
}

/// The record an open proposal came from.
fn proposed(each: Proposal) -> Record {
  project_records.SettingProposed(
    id: each.id,
    key: project_overrides.key_word(each.key),
    values: each.values,
    reason: each.reason,
    at_ms: each.at_ms,
  )
}
