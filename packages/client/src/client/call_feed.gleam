//// The one process that holds the daemon's journal of tool calls
//// (protocol-change/161).
////
//// Every session of the daemon writes to it and one reader takes from it. The file
//// is `storage/call_journal`'s. This process gives it one owner, so that the numbers
//// of the records are in the order they were written across all sessions, and a
//// reader that sees numbers 7 and 9 knows that something is missing.
////
//// ## A write is an answer
////
//// `note` returns once the record is on disk, or says that it is not. That is what
//// lets the caller keep the rule of the feed: a call that can't be written down
//// doesn't run. A feed that dropped records under load, or while its disk was full,
//// would be a way for an agent to act unseen.
////
//// ## Reading removes
////
//// A reader says how far it has got, and everything up to there is deleted. The
//// daemon is not the place where the history is kept: the reader stores what it was
//// given before it asks for more. What is waiting is bounded, and when it is over the
//// bound the oldest records go. The reader sees that as a gap in the numbers.
////
//// ## Flow
////
//// `start` → `note` → `read`
////
//// 1. `start` opens the journal, or fails the daemon's startup.
//// 2. `note` writes one record.
//// 3. `read` confirms what the reader has and gives it the next page.

import broker/internal/call
import core/json.{type JsonValue}
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/result
import gleam/string
import storage/call_journal
import weft/actor

/// The file, in the daemon's state root.
pub const file_name = "tool-calls.db"

/// The most bytes of records that wait for the reader. About a day of a very busy
/// daemon, and small enough not to fill the disk of a small one.
pub const most_held = 268_435_456

/// The most bytes of records in one page, which leaves room for the rest of the
/// reply in one frame of the control socket.
pub const page_bytes = 48_000

/// How long a caller waits for a record to be on disk.
const note_ms = 10_000

/// How long a reader waits for a page.
const read_ms = 10_000

/// The running journal.
pub opaque type Feed {
  Feed(subject: Subject(Message))
}

/// The actor's mailbox.
pub opaque type Message {
  Note(record: String, reply: Subject(Result(Nil, String)))
  Read(name: String, after: Int, reply: Subject(Result(Page, ReadError)))
}

/// What a reader is given.
pub type Page {
  Page(
    /// The name of this journal. A new file has a new name, so a reader can't take
    /// the numbers of one for those of another.
    name: String,
    /// The records, oldest first.
    records: List(call_journal.Record),
    /// Whether there is more to read now.
    rest: call_journal.Rest,
  )
}

/// Why a reader is given nothing.
pub type ReadError {
  /// It claims a record this journal has not written yet.
  Ahead(last: Int)

  /// The journal could not be read.
  Unreadable(reason: String)
}

/// The process's state.
type State {
  State(journal: call_journal.Journal, clock: fn() -> Int)
}

/// Opens the journal and starts its process, linked to the caller.
///
/// ## Examples
///
/// ```gleam
/// // call_feed.start(state_root <> "/tool-calls.db", ffi_os.system_time_ms)
/// ```
pub fn start(path: String, clock: fn() -> Int) -> Result(Feed, String) {
  // The name is used only by a file that is new.
  let name =
    crypto.strong_random_bytes(16)
    |> bit_array.base16_encode
    |> string.lowercase

  let started =
    actor.new_with_initialiser(10_000, fn(subject) {
      use journal <- result.map(
        call_journal.open(path, feed: name) |> result.map_error(described),
      )
      actor.initialised(State(journal:, clock:)) |> actor.returning(subject)
    })
    |> actor.on_message(handle)
    |> actor.start

  // Only the reason survives of a failed start, which the operator reads.
  case started {
    Ok(running) -> Ok(Feed(subject: running.data))
    Error(reason) ->
      Error(
        "the tool call journal "
        <> path
        <> " could not be opened: "
        <> string.inspect(reason),
      )
  }
}

/// Writes one record, which `call_record.encode` made. `Ok` means that it is on
/// disk. After an `Error` it may still be written later, so a caller that then
/// doesn't act leaves at worst a call that was announced and never ran.
///
/// ## Examples
///
/// ```gleam
/// // call_feed.note(feed, call_record.encode(call, event))
/// ```
pub fn note(feed: Feed, record: String) -> Result(Nil, String) {
  case call.try_call(feed.subject, waiting: note_ms, sending: Note(record, _)) {
    Ok(written) -> written
    Error(call.NoReply) -> Error("the journal did not answer in time")
    Error(call.CalleeGone) -> Error("the journal is not running")
  }
}

/// The records after a place. If `name` is this journal's, everything up to `after`
/// is confirmed and deleted first. With any other name, the empty one of a reader
/// that has none yet included, nothing is deleted and the page is the first one.
///
/// ## Examples
///
/// ```gleam
/// // call_feed.read(feed, name: "", after: 0)
/// ```
pub fn read(
  feed: Feed,
  name name: String,
  after after: Int,
) -> Result(Page, ReadError) {
  let asked =
    call.try_call(feed.subject, waiting: read_ms, sending: Read(name, after, _))

  // A process that is gone or stuck is a fault to report and not an empty page.
  case asked {
    Ok(page) -> page
    Error(_) -> Error(Unreadable("the journal did not answer"))
  }
}

/// Handles one message. Neither can stop the process: a fault of the file is the
/// answer to whoever asked.
fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  // Each arm answers exactly once.
  case message {
    Note(record:, reply:) ->
      call_journal.append(
        state.journal,
        record,
        state.clock(),
        most_bytes: most_held,
      )
      |> result.replace(Nil)
      |> result.map_error(described)
      |> process.send(reply, _)
    Read(name:, after:, reply:) ->
      process.send(reply, page(state.journal, name, after))
  }

  actor.continue(state)
}

/// Confirms what the reader has, then reads on from there.
fn page(
  journal: call_journal.Journal,
  name: String,
  after: Int,
) -> Result(Page, ReadError) {
  let unreadable = fn(error) { Unreadable(described(error)) }
  use head <- result.try(
    call_journal.head(journal) |> result.map_error(unreadable),
  )

  // A number from another journal says nothing about this one, so it confirms
  // nothing here.
  let known = name == head.feed
  use <- bool.guard(
    when: known && after > head.last_seq,
    return: Error(Ahead(last: head.last_seq)),
  )

  // The reader's word is taken before anything is read, so what it has is deleted
  // even if the read then fails.
  use from <- result.try(case known {
    True ->
      call_journal.confirm(journal, after)
      |> result.replace(after)
      |> result.map_error(unreadable)
    False -> Ok(0)
  })

  use found <- result.map(
    call_journal.read(journal, after: from, most_bytes: page_bytes)
    |> result.map_error(unreadable),
  )

  Page(name: head.feed, records: found.records, rest: found.rest)
}

/// A fault of the file in words, for the log and for the call that was refused.
fn described(error: call_journal.Error) -> String {
  case error {
    call_journal.Unsupported -> "the file is not a tool call journal"
    call_journal.Invalid(reason:)
    | call_journal.MalformedRow(reason:)
    | call_journal.Database(reason:) -> reason
  }
}

/// A page as the reply to `tools.calls`. A record that no longer reads as JSON is
/// given as its text, because the reader has to be able to get past it.
///
/// ## Examples
///
/// ```gleam
/// // call_feed.page_json(page)
/// // -> {"feed":"9f…","items":[{"seq":1,"at_ms":…,"call":{…}}],"more":false}
/// ```
pub fn page_json(page: Page) -> JsonValue {
  let items =
    list.map(page.records, fn(record) {
      json.Object([
        #("seq", json.Int(record.seq)),
        #("at_ms", json.Int(record.at_ms)),
        #(
          "call",
          json.parse(record.record_json)
            |> result.lazy_unwrap(fn() { json.String(record.record_json) }),
        ),
      ])
    })

  json.Object([
    #("feed", json.String(page.name)),
    #("items", json.Array(items)),
    #("more", json.Bool(page.rest == call_journal.More)),
  ])
}
