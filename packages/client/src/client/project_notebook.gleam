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
import gleam/option.{type Option, None, Some}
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
    /// Whose words it rests on.
    from: From,
  )
}

/// Whose message a note rests on. The two are counted and shown apart.
pub type From {
  /// A post of the owner's.
  FromOwner

  /// A message of somebody the owner lists, which is only what they said.
  FromOther(
    /// Who sent it, as the source names them.
    sender: String,
  )
}

/// The most notes of what others said. A new one beyond it takes the place of
/// the oldest of them, and never of one of the owner's.
pub const max_heard = 20

/// The most characters of another's message that are copied beside a note.
pub const max_heard_said = 500

/// A value the router proposes for one of the project's settings.
pub type Proposal {
  Proposal(
    /// The proposal's id, which `projects.settle_proposal` takes.
    id: String,
    /// What it would change.
    subject: Subject,
    /// The proposed value, in the words the setting is written in.
    values: List(String),
    /// The router's reason.
    reason: String,
    /// When it was made, in milliseconds since the epoch.
    at_ms: Int,
  )
}

/// What a proposal would change.
pub type Subject {
  /// One of the proposable settings.
  Setting(key: project_overrides.Key)

  /// The project's instructions, which are kept in the catalogue and not among
  /// the settings. The proposal's values are the new text and the text it was
  /// written against, so an approval can't undo an edit made since.
  Instructions
}

/// The word a proposal for the instructions is written under.
pub const instructions_word = "instructions"

/// The most characters of proposed instructions. A card is read on a phone, and
/// a longer text is for the owner to write.
pub const max_instructions_chars = 4000

/// The word a subject is written under, in the ledger and on a card.
///
/// ## Examples
///
/// ```gleam
/// assert project_notebook.subject_word(project_notebook.Instructions)
///   == "instructions"
/// ```
pub fn subject_word(subject: Subject) -> String {
  case subject {
    Setting(key) -> project_overrides.key_word(key)
    Instructions -> instructions_word
  }
}

/// The soonest a reminder may first fire.
pub const min_delay_ms = 300_000

/// The latest a reminder may first fire, and how long a repeating one lasts.
pub const max_delay_ms = 2_592_000_000

/// The shortest time between the firings of a repeating reminder.
pub const min_every_ms = 14_400_000

/// Something the router is to be woken for.
pub type Reminder {
  Reminder(
    /// Its id, which `drop` takes.
    id: String,
    /// What the router is to look at.
    text: String,
    /// When it next fires.
    due_ms: Int,
    /// The time between firings, or none for one that fires once.
    every_ms: Option(Int),
    /// When a repeating one stops.
    until_ms: Int,
    /// Who set it, `owner` or `router`.
    by: String,
  )
}

/// The record of a new reminder, or why it doesn't fit. `limit` is how many the
/// owner's file lets wait: each firing is a turn of the router's model, which the
/// owner pays for.
///
/// ## Examples
///
/// ```gleam
/// // project_notebook.remindable(book, 50, "owner", "m-1", "check CI", 3_600_000, None, now)
/// ```
pub fn remindable(
  book: Notebook,
  limit: Int,
  by: String,
  id: String,
  text: String,
  delay_ms: Int,
  every_ms: Option(Int),
  now: Int,
) -> Result(Record, String) {
  // A reminder that does not repeat has no gap to bound.
  let every_fits = case every_ms {
    Some(gap) -> gap >= min_every_ms && gap <= max_delay_ms
    None -> True
  }

  // Each refusal names the bound that was crossed.
  case
    list.length(book.reminders) < limit,
    delay_ms >= min_delay_ms && delay_ms <= max_delay_ms,
    every_fits
  {
    False, _, _ ->
      Error(
        "the project holds at most "
        <> int.to_string(limit)
        <> " reminders; drop one first",
      )
    True, False, _ ->
      Error("a reminder fires from 5 minutes to 30 days from now")
    True, True, False ->
      Error("a repeating reminder fires at most every 4 hours")
    True, True, True ->
      Ok(project_records.ReminderSet(
        id:,
        text: string.trim(text),
        due_ms: now + delay_ms,
        every_ms:,
        until_ms: now + max_delay_ms,
        by:,
      ))
  }
}

/// The reminder that has been due longest, if any.
///
/// ## Examples
///
/// ```gleam
/// assert project_notebook.due(project_notebook.empty, 0) == Error(Nil)
/// ```
pub fn due(book: Notebook, now: Int) -> Result(Reminder, Nil) {
  list.filter(book.reminders, fn(each) { each.due_ms <= now })
  |> list.sort(fn(a, b) { int.compare(a.due_ms, b.due_ms) })
  |> list.first
}

/// The reminders after one fired: a repeating one moves on from when it fired,
/// so a daemon that slept sends it once and not once for every gap it missed.
fn fired(reminders: List(Reminder), id: String, at_ms: Int) -> List(Reminder) {
  list.filter_map(reminders, fn(each) {
    case each.id == id, each.every_ms {
      False, _ -> Ok(each)
      True, None -> Error(Nil)
      True, Some(gap) if at_ms + gap <= each.until_ms ->
        Ok(Reminder(..each, due_ms: at_ms + gap))
      True, Some(_) -> Error(Nil)
    }
  })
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
    /// The reminders that wait.
    reminders: List(Reminder),
  )
}

/// A notebook with nothing in it.
///
/// ## Examples
///
/// ```gleam
/// assert project_notebook.empty.notes == []
/// ```
pub const empty = Notebook(notes: [], open: [], declined: [], reminders: [])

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
  // Only the owner's notes are counted. What others said has its own bound.
  case list.count(book.notes, fn(note) { !heard(note) }) < max_notes {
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
) -> Result(#(Subject, List(String)), String) {
  let words =
    list.map(proposable_keys, project_overrides.key_word)
    |> list.append([instructions_word])
  use key <- result.try(
    list.find(proposable_keys, fn(key) {
      project_overrides.key_word(key) == word
    })
    |> result.map_error(fn(_) {
      "only these can be proposed: " <> string.join(words, ", ")
    }),
  )

  // The value is checked as the owner's own change is, so a card can't offer
  // one that approving would refuse.
  use override <- result.try(project_overrides.parse(key, [value]))
  let #(_, values) = project_overrides.words(override)

  room(book, Setting(key), values, held(override))
}

/// New instructions, checked against the ones the project has, or why they
/// can't be proposed.
///
/// ## Examples
///
/// ```gleam
/// // project_notebook.proposable_instructions(book, "Run make check.", "")
/// // -> Ok(#(project_notebook.Instructions, ["Run make check.", ""]))
/// ```
pub fn proposable_instructions(
  book: Notebook,
  value: String,
  now: String,
) -> Result(#(Subject, List(String)), String) {
  let text = string.trim(value)

  // A longer text than a card can show is not one the owner can judge there.
  case string.length(text) {
    0 -> Error("the instructions can't be empty; ask the owner to clear them")
    long if long > max_instructions_chars ->
      Error(
        "the instructions are too long to propose; at most "
        <> int.to_string(max_instructions_chars)
        <> " characters",
      )
    _ -> room(book, Instructions, [text, now], text == string.trim(now))
  }
}

/// Whether there is room on the owner's cards for this proposal.
fn room(
  book: Notebook,
  subject: Subject,
  values: List(String),
  in_force: Bool,
) -> Result(#(Subject, List(String)), String) {
  // The second value of an instructions proposal is what it was written against,
  // so only the text itself decides whether two proposals say the same.
  let same = fn(each: Proposal) {
    each.subject == subject && list.take(each.values, 1) == list.take(values, 1)
  }
  let others = list.filter(book.open, fn(each) { each.subject != subject })

  // Each refusal says what the router can do instead, if anything.
  case
    in_force,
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
    False, False, False, True -> Ok(#(subject, values))
  }
}

/// The subject a ledger word names.
fn subject_of(word: String) -> Result(Subject, Nil) {
  case word == instructions_word {
    True -> Ok(Instructions)
    False ->
      project_overrides.key_from_word(word)
      |> result.map(Setting)
      |> result.replace_error(Nil)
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
  // Only the notebook's own records change it.
  case written {
    project_records.NoteKept(id:, text:, post:, said:, at_ms:) ->
      Notebook(
        ..book,
        notes: list.append(book.notes, [
          Note(id:, text:, post:, said:, at_ms:, from: FromOwner),
        ]),
      )
    project_records.NoteHeard(id:, text:, post:, from:, said:, at_ms:) -> {
      let note =
        Note(id:, text:, post:, said:, at_ms:, from: FromOther(sender: from))
      Notebook(..book, notes: evicted(list.append(book.notes, [note])))
    }
    project_records.NoteDropped(id:, by: _) ->
      Notebook(
        ..book,
        notes: list.filter(book.notes, fn(note) { note.id != id }),
      )
    project_records.SettingProposed(id:, key:, values:, reason:, at_ms:) ->
      case subject_of(key) {
        Error(_) -> book

        // A new value for a setting takes the place of the one that waits, so
        // the owner never has two cards that undo each other.
        Ok(subject) ->
          Notebook(
            ..book,
            open: list.filter(book.open, fn(each) { each.subject != subject })
              |> list.append([
                Proposal(id:, subject:, values:, reason:, at_ms:),
              ]),
          )
      }
    project_records.ProposalSettled(id:, ruling:, by: _, at_ms: _) ->
      settled(book, id, ruling)
    project_records.ReminderSet(id:, text:, due_ms:, every_ms:, until_ms:, by:) ->
      Notebook(
        ..book,
        reminders: list.append(book.reminders, [
          Reminder(id:, text:, due_ms:, every_ms:, until_ms:, by:),
        ]),
      )
    project_records.ReminderFired(id:, at_ms:) ->
      Notebook(..book, reminders: fired(book.reminders, id, at_ms))
    project_records.ReminderDropped(id:) ->
      Notebook(
        ..book,
        reminders: list.filter(book.reminders, fn(each) { each.id != id }),
      )
    _ -> book
  }
}

/// The notes with the oldest of what others said dropped beyond `max_heard`.
fn evicted(notes: List(Note)) -> List(Note) {
  let over = list.count(notes, heard) - max_heard

  // Notes are oldest first, so the first found is the one to go.
  case over > 0, list.split_while(notes, fn(note) { !heard(note) }) {
    True, #(before, [_, ..after]) -> evicted(list.append(before, after))
    True, _ | False, _ -> notes
  }
}

/// Whether a note rests on somebody else's words.
fn heard(note: Note) -> Bool {
  case note.from {
    FromOther(_) -> True
    FromOwner -> False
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
      case note.from {
        FromOwner ->
          project_records.NoteKept(
            id: note.id,
            text: note.text,
            post: note.post,
            said: note.said,
            at_ms: note.at_ms,
          )
        FromOther(sender:) ->
          project_records.NoteHeard(
            id: note.id,
            text: note.text,
            post: note.post,
            from: sender,
            said: note.said,
            at_ms: note.at_ms,
          )
      }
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

  // A reminder is written as it now stands, so its next firing is kept.
  let reminders =
    list.map(book.reminders, fn(each) {
      project_records.ReminderSet(
        id: each.id,
        text: each.text,
        due_ms: each.due_ms,
        every_ms: each.every_ms,
        until_ms: each.until_ms,
        by: each.by,
      )
    })

  list.flatten([notes, declined, list.map(book.open, proposed), reminders])
}

/// The record an open proposal came from.
fn proposed(each: Proposal) -> Record {
  project_records.SettingProposed(
    id: each.id,
    key: subject_word(each.subject),
    values: each.values,
    reason: each.reason,
    at_ms: each.at_ms,
  )
}
