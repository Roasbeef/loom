//// What the owner and a project's router said to each other, as
//// `projects.conversation` reads it (protocol-change/139).
////
//// A conversation has three kinds of entry, each at the ledger line that made
//// it:
////
//// - A **post** is the owner's message. The engine holds the trigger with what
////   became of it, and the host holds its text and the line it arrived at, so
////   nothing about a post is kept here.
//// - An **answer** is what the router replied to a post. It is a host record,
////   and its line and time are not in the record, so `Said` keeps them.
//// - A **ticket** entry says that a ticket came to need a person, or ended. No
////   line of the ledger says so. `changes` finds it by comparing the tickets
////   before and after each event, so a replay finds the same entries that the
////   live actor did, and no model writes one.
////
//// ## Flow
////
//// `changes`, `reply` → a list of `Said` → `kept` → `encode` → `decoder`
////                                       ↘ `page`
////
//// The actor adds what `changes` and `reply` give for every line it writes or
//// replays. A compaction deletes the lines, so it writes `kept` in its snapshot
//// document and a restart reads that back. An entry goes when its post or its
//// ticket does, thirty days after either is over. `page` puts the posts and the
//// rest in order and cuts a page that fits a reply frame.
////
//// Texts are the owner's and the router's. The router has read what strangers
//// wrote, so a client draws an answer as untrusted text.

import core/json.{type JsonValue}
import gleam/dict
import gleam/dynamic/decode
import gleam/int
import gleam/json as wire
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import project/model
import project/stage
import project/state.{type State}

/// The most entries on a page.
pub const page_entries = 50

/// The most bytes the entries of a page encode to. A reply frame holds 65,536,
/// and the rest of the reply needs little.
pub const page_bytes = 48_000

/// The most bytes a text encodes to in an entry. One that is longer is cut and
/// says so, so that no entry can be too big for a page of its own.
const text_bytes = 40_000

/// How many code points of a text that is too long are kept. A code point
/// encodes to at most six bytes, so these always fit `text_bytes`.
const cut_chars = 6600

/// An entry that the engine's state does not hold.
pub type Said {
  /// The router replied to a post.
  Replied(
    /// The ledger line of the reply.
    seq: Int,
    /// When it was written, in Unix milliseconds.
    at_ms: Int,
    /// The post it replies to.
    trigger: String,
    /// The text.
    text: String,
  )

  /// A ticket came to need a person, or ended.
  Changed(
    /// The ledger line of the event that did it.
    seq: Int,
    /// When it was written, in Unix milliseconds.
    at_ms: Int,
    /// The ticket.
    ticket: String,
    /// The stage it came to, as the board writes it.
    stage: String,
  )
}

/// A page of the conversation.
pub type Page {
  Page(
    /// The entries, oldest first.
    entries: List(JsonValue),
    /// What to ask for as `before` to read the page above, or none when this
    /// one holds the start.
    next: Option(Int),
  )
}

// --- what is kept -------------------------------------------------------------

/// Whether a trigger is a post of the owner's to the project. A turn that a
/// person typed into a worker's session is the owner's as well and joins the
/// thread of its ticket. It was said to the worker, so it is not one.
///
/// ## Examples
///
/// ```gleam
/// // project_conversation.is_post(stored) == True
/// ```
pub fn is_post(stored: state.TriggerRecord) -> Bool {
  model.from_owner(stored.trigger)
  && stored.trigger.thread.value == stored.trigger.id.value
}

/// The entry for a reply the router wrote, or nothing for one to anybody but the
/// owner.
///
/// ## Examples
///
/// ```gleam
/// // project_conversation.reply(state, 43, now, "r-7", "Nothing is left.")
/// ```
pub fn reply(
  current: State,
  seq: Int,
  at_ms: Int,
  trigger: String,
  text: String,
) -> List(Said) {
  case dict.get(current.triggers, model.TriggerId(trigger)) {
    Ok(stored) ->
      case is_post(stored) {
        True -> [Replied(seq:, at_ms:, trigger:, text:)]
        False -> []
      }
    Error(Nil) -> []
  }
}

/// The entries of the event between two states: one for each ticket that came to
/// need a person, for something it did not need one for before, or that ended.
///
/// ## Examples
///
/// ```gleam
/// assert project_conversation.changes(state, state, 1, 0) == []
/// ```
pub fn changes(
  before: State,
  after: State,
  seq: Int,
  at_ms: Int,
) -> List(Said) {
  // Most events leave every ticket as it was.
  case before.tickets == after.tickets {
    True -> []
    False ->
      state.tickets_oldest_first(after)
      |> list.filter_map(fn(ticket) {
        let now = state.stage_of(ticket)
        let was =
          dict.get(before.tickets, ticket.id) |> result.map(state.stage_of)

        // A ticket that stays where it was has nothing new to say.
        case was != Ok(now) && worth_saying(now) {
          True ->
            Ok(Changed(
              seq:,
              at_ms:,
              ticket: ticket.id.value,
              stage: stage.to_string(now),
            ))
          False -> Error(Nil)
        }
      })
  }
}

/// Whether coming to a stage is an entry.
fn worth_saying(now: stage.Stage) -> Bool {
  case now {
    stage.StageEnded(_) -> True
    _ -> stage.needs_person(now)
  }
}

/// The entries whose post or ticket the state still holds.
///
/// ## Examples
///
/// ```gleam
/// assert project_conversation.kept([], state) == []
/// ```
pub fn kept(said: List(Said), current: State) -> List(Said) {
  list.filter(said, fn(each) {
    case each {
      Replied(trigger:, ..) ->
        dict.has_key(current.triggers, model.TriggerId(trigger))
      Changed(ticket:, ..) ->
        dict.has_key(current.tickets, model.TicketId(ticket))
    }
  })
}

// --- the page -----------------------------------------------------------------

/// The newest entries before the ledger line `before`, oldest first. `arrived`
/// is the line a trigger arrived at, and `text_of` is its text.
///
/// ## Examples
///
/// ```gleam
/// // project_conversation.page(state, said, arrived, text_of, None)
/// ```
pub fn page(
  current: State,
  said: List(Said),
  arrived: fn(String) -> Result(Int, Nil),
  text_of: fn(String) -> String,
  before: Option(Int),
) -> Page {
  let posts =
    dict.values(current.triggers)
    |> list.filter(is_post)
    |> list.filter_map(fn(stored) {
      arrived(stored.trigger.id.value)
      |> result.map(fn(seq) {
        #(seq, fn() { post_json(stored, seq, text_of(stored.trigger.id.value)) })
      })
    })
  let rest =
    list.map(said, fn(each) { #(each.seq, fn() { said_json(current, each) }) })

  // An entry is only encoded when the page has come to it, so a long
  // conversation costs a sort and not its text.
  list.append(posts, rest)
  |> list.filter(fn(entry) {
    option.map(before, fn(limit) { entry.0 < limit }) |> option.unwrap(True)
  })
  |> list.sort(fn(a, b) { int.compare(b.0, a.0) })
  |> list.chunk(fn(entry) { entry.0 })
  |> fill([], 0, 0)
}

/// Takes lines' entries, newest first, while the page has room. The entries of
/// one line stay together, because `next` names a line and would skip the rest.
fn fill(
  lines: List(List(#(Int, fn() -> JsonValue))),
  taken: List(#(Int, JsonValue)),
  count: Int,
  bytes: Int,
) -> Page {
  // Running out of lines is the start of the conversation, and running out of
  // room is where the page above begins.
  case lines {
    [] -> Page(entries: list.map(taken, fn(entry) { entry.1 }), next: None)
    [line, ..older] -> {
      let entries = list.map(line, fn(entry) { #(entry.0, entry.1()) })
      let more = count + list.length(entries)
      let size =
        list.fold(entries, bytes, fn(sum, entry) {
          sum + string.byte_size(json.to_string(entry.1)) + 1
        })

      // The first line always fits, by the bound on a text.
      case more > page_entries || size > page_bytes, taken {
        True, [oldest, ..] ->
          Page(
            entries: list.map(taken, fn(entry) { entry.1 }),
            next: Some(oldest.0),
          )
        True, [] | False, _ ->
          fill(older, list.append(entries, taken), more, size)
      }
    }
  }
}

/// A post as an entry: the owner's text, and what has become of it by now.
fn post_json(stored: state.TriggerRecord, seq: Int, text: String) -> JsonValue {
  let #(outcome, ticket) = outcome_of(stored.fate)
  json.Object([
    #("kind", json.String("post")),
    #("seq", json.Int(seq)),
    #("at_ms", json.Int(stored.trigger.at_ms)),
    #("trigger", json.String(stored.trigger.id.value)),
    #("outcome", json.String(outcome)),
    #("ticket", case ticket {
      Some(found) -> json.String(found.value)
      None -> json.Null
    }),
    ..bounded(text)
  ])
}

/// A reply or a change of a ticket as an entry. A ticket's title is read as it is
/// now, and so is not in what is kept.
fn said_json(current: State, each: Said) -> JsonValue {
  case each {
    Replied(seq:, at_ms:, trigger:, text:) ->
      json.Object([
        #("kind", json.String("answer")),
        #("seq", json.Int(seq)),
        #("at_ms", json.Int(at_ms)),
        #("trigger", json.String(trigger)),
        ..bounded(text)
      ])
    Changed(seq:, at_ms:, ticket:, stage:) ->
      json.Object([
        #("kind", json.String("ticket")),
        #("seq", json.Int(seq)),
        #("at_ms", json.Int(at_ms)),
        #("ticket", json.String(ticket)),
        #("title", json.String(title_of(current, ticket))),
        #(
          "change",
          json.String(case string.starts_with(stage, "ended/") {
            True -> "ended"
            False -> "needs_person"
          }),
        ),
        #("stage", json.String(stage)),
      ])
  }
}

fn title_of(current: State, ticket: String) -> String {
  dict.get(current.tickets, model.TicketId(ticket))
  |> result.map(fn(found) { model.title_text(found.title) })
  |> result.unwrap("")
}

/// A text's fields: the text, cut when its encoding is too long for an entry,
/// and whether it was.
fn bounded(text: String) -> List(#(String, JsonValue)) {
  case string.byte_size(json.to_string(json.String(text))) <= text_bytes {
    True -> [#("text", json.String(text)), #("truncated", json.Bool(False))]
    False -> [
      #(
        "text",
        json.String(
          string.to_utf_codepoints(text)
          |> list.take(cut_chars)
          |> string.from_utf_codepoints,
        ),
      ),
      #("truncated", json.Bool(True)),
    ]
  }
}

/// What became of a post, in the conversation's words, and the ticket it opened,
/// joined, reopened or stopped.
fn outcome_of(fate: state.Fate) -> #(String, Option(model.TicketId)) {
  case fate {
    state.Awaiting | state.Offered | state.Decided(state.Held(_)) -> #(
      "waiting",
      None,
    )
    state.Decided(state.Answered) -> #("answered", None)
    state.Decided(state.Accepted(ticket:))
    | state.Decided(state.Attached(ticket:))
    | state.Decided(state.Resumed(ticket:))
    | state.Decided(state.Delivered(ticket:)) -> #("ticket", Some(ticket))
    state.Decided(state.StoppedTicket(ticket:)) -> #("stopped", Some(ticket))
    state.Decided(state.Unrouted(_)) -> #("unrouted", None)

    // Only `Ignored` is reached by an owner's post. The gate admits every one
    // of them, and only inferred work is shed or observed.
    state.Decided(state.Ignored)
    | state.Decided(state.Shed)
    | state.Decided(state.WouldAccept)
    | state.Decided(state.OwnMessage)
    | state.Decided(state.RecordedOnly) -> #("ignored", None)
  }
}

// --- the snapshot document -----------------------------------------------------

/// Writes an entry for the snapshot document.
///
/// ## Examples
///
/// ```gleam
/// // project_conversation.encode(entry)
/// ```
pub fn encode(each: Said) -> wire.Json {
  case each {
    Replied(seq:, at_ms:, trigger:, text:) ->
      wire.object([
        #("k", wire.string("reply")),
        #("seq", wire.int(seq)),
        #("at_ms", wire.int(at_ms)),
        #("trigger", wire.string(trigger)),
        #("text", wire.string(text)),
      ])
    Changed(seq:, at_ms:, ticket:, stage:) ->
      wire.object([
        #("k", wire.string("ticket")),
        #("seq", wire.int(seq)),
        #("at_ms", wire.int(at_ms)),
        #("ticket", wire.string(ticket)),
        #("stage", wire.string(stage)),
      ])
  }
}

/// Reads an entry of the snapshot document.
///
/// ## Examples
///
/// ```gleam
/// // decode.list(project_conversation.decoder())
/// ```
pub fn decoder() -> decode.Decoder(Said) {
  use kind <- decode.field("k", decode.string)
  use seq <- decode.field("seq", decode.int)
  use at_ms <- decode.field("at_ms", decode.int)

  // The kinds are a closed set, as the document's version is.
  case kind {
    "reply" -> {
      use trigger <- decode.field("trigger", decode.string)
      use text <- decode.field("text", decode.string)
      decode.success(Replied(seq:, at_ms:, trigger:, text:))
    }
    "ticket" -> {
      use ticket <- decode.field("ticket", decode.string)
      use stage <- decode.field("stage", decode.string)
      decode.success(Changed(seq:, at_ms:, ticket:, stage:))
    }
    _ -> decode.failure(Replied(0, 0, "", ""), "a conversation entry")
  }
}
