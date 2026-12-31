//// What a project has to say to the room a relay brought a message from, until
//// the relay has read it (protocol-change/157).
////
//// The daemon knows neither the room nor its credentials, so it cannot post
//// there. It keeps what there is to post, and the relay asks for it. Two kinds of
//// thing wait here, each about one message the relay delivered:
////
//// - A **reply** is what the router wrote. The router has read strangers' text
////   and the project's code, so its words wait for the owner to send, unless the
////   owner's file says that this relay's need not. A reply that waits is a
////   `Draft` and no relay can see it.
//// - **Progress** is what became of the message: it opened a ticket, joined one,
////   was declined, or its ticket ended. `follow` finds it by comparing the
////   engine's state before and after each event, so no model writes it and nothing
////   has to be held.
////
//// A third kind is about no message: a **new thread** or a hand-off that the router
//// starts itself (`project_starts`). It waits and is released as a reply is.
////
//// ## Nothing lost, and nothing twice
////
//// Everything here is a fold over the ledger's lines, as the conversation is. An
//// item is in the outbox exactly when the line that made it is on disk, and a
//// restart folds the same lines into the same items under the same ids. An id is
//// the line's number and a place within the line, so it only ever grows, and a
//// reply gets its id when it is released. One the owner sends a day late is
//// therefore after everything the relay has already read, and no cursor can have
//// passed it.
////
//// The relay names the last item it stored and gets what is after it. That name is
//// also the receipt: a line in the ledger lets the project forget everything up to
//// it. A relay that dies before it stored a page asks with the old name and is
//// given the same items, under the ids it can tell a repeat by.
////
//// ## Flow
////
//// `follow`, `replied` → `settled` → `page` → `confirmed` → `kept` → `encode`
////
//// 1. `follow` runs for every engine event, and `replied` for every reply of the
////    router's.
//// 2. `settled` turns a draft into an item, or drops it.
//// 3. `page` is what a relay reads, and `confirmed` what its next question says it
////    has.
//// 4. `kept` bounds what nobody reads, and `encode` carries the rest through a
////    compaction, which deletes the lines.

import client/project_records.{type ReplyRuling, DiscardReply, SendReply}
import client/project_relay
import client/project_starts.{type Started}
import core/json.{type JsonValue}
import gleam/bool
import gleam/dict
import gleam/dynamic/decode
import gleam/int
import gleam/json as wire
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order.{type Order}
import gleam/result
import gleam/string
import project/model
import project/state.{type State}

/// The most items on a page.
pub const page_items = 50

/// The most bytes the items of a page encode to. A reply frame holds 65,536.
pub const page_bytes = 48_000

/// The most bytes a reply's text encodes to. It is a third of a page, so a page
/// always has room for one.
pub const max_text_bytes = 16_384

/// The most items of one relay, and the most drafts, that outlive a compaction.
pub const max_kept = 1000

/// Where an item is in the project's history. Ids are ordered as they were given
/// out, across restarts and compactions.
pub type Id {
  Id(
    /// The ledger line that made the item.
    seq: Int,
    /// The item's place among those of the same line.
    place: Int,
  )
}

/// The id before every item's, which a relay that has read nothing asks after.
pub const start = Id(0, 0)

/// The message an item is about, in the relay's own names.
pub type About {
  About(
    /// The relay that brought it.
    source: String,
    /// The relay's id for the message.
    request: String,
    /// The relay's id for its thread.
    thread: String,
  )
}

/// How a ticket ended, as far as the person who asked needs to know.
pub type Ending {
  /// Its work was merged.
  Done

  /// It ended without.
  ClosedWithout
}

/// One thing that happened to a message.
pub type Step {
  /// It became work of its own.
  Opened(
    /// The ticket.
    ticket: String,
  )

  /// It was added to a ticket's work.
  Joined(
    /// The ticket.
    ticket: String,
  )

  /// It will not be worked on.
  Declined

  /// It was answered, and that was all it asked. The answer is the item before
  /// this one.
  Answered

  /// It stopped a ticket.
  Stopped(
    /// The ticket.
    ticket: String,
  )

  /// The ticket it opened or joined ended.
  Ended(
    /// The ticket.
    ticket: String,
    /// How.
    ending: Ending,
  )

  /// The ticket it opened or joined had ended and is worked on again.
  Reopened(
    /// The ticket.
    ticket: String,
  )
}

/// What an item says.
pub type Content {
  /// The router's words, which the owner let go.
  Reply(
    /// `acknowledge`, `clarify`, `decline` or `answer`.
    purpose: String,
    /// The text. A model wrote it.
    text: String,
  )

  /// What became of the message. No model wrote it.
  Progress(
    /// The step.
    step: Step,
  )
}

/// Something for a relay to post.
pub type Item {
  /// It is about a message the relay delivered.
  Item(
    /// Its place in the order, and its name.
    id: Id,
    /// When it was made, in Unix milliseconds.
    at_ms: Int,
    /// The message it is about.
    about: About,
    /// What it says.
    content: Content,
  )

  /// It opens a thread of its own (protocol-change/160).
  NewThread(
    /// Its place in the order, and its name.
    id: Id,
    /// When it was made, in Unix milliseconds.
    at_ms: Int,
    /// The relay.
    source: String,
    /// What to post, for whom, and under which id.
    post: project_starts.Post,
  )
}

/// A reply that waits for the owner.
pub type Draft {
  Draft(
    /// What `projects.settle_reply` takes to name it.
    key: String,
    /// When the router wrote it, in Unix milliseconds.
    at_ms: Int,
    /// The message it answers.
    about: About,
    /// `acknowledge`, `clarify`, `decline` or `answer`.
    purpose: String,
    /// The router's text.
    text: String,
  )
}

/// Everything that waits, for every relay of a project.
pub type Outbox {
  Outbox(
    /// Items no relay has confirmed, newest first.
    items: List(Item),
    /// Replies the owner has not ruled on, newest first.
    drafts: List(Draft),
    /// The threads and hand-offs the router started, newest first. One that waits
    /// for the owner is here and not among the drafts, because it goes on from
    /// there.
    started: List(Started),
  )
}

/// A page of a relay's items.
pub type Page {
  Page(
    /// The items, oldest first.
    items: List(Item),
    /// Whether there is more after them.
    rest: Rest,
  )
}

/// Whether a page is the last there is for now.
pub type Rest {
  /// Nothing is after it.
  NoMore

  /// Asking after its last item brings more.
  More
}

/// An outbox with nothing in it.
pub const empty = Outbox([], [], [])

// --- progress -----------------------------------------------------------------

/// Where a message stands with the project. Only the engine's state says it, so
/// two states are all that `follow` needs.
type Standing {
  /// The project has not said what it will do with it.
  Undecided

  /// Nothing will be done, unless a person queues it again.
  TurnedDown

  /// The router answered it. Nobody has the words until the owner rules on them,
  /// so `settled` makes the step and not `follow`.
  WasAnswered

  /// It stopped a ticket, and that was all it asked.
  StoppedOne(ticket: String)

  /// It is a ticket's work. `first` is the step that made it so.
  OnTicket(first: Step, ticket: String, ended: Option(Ending))
}

/// The outbox after an engine event written at line `seq`, with a progress item
/// for each step the event took a relayed message through.
///
/// ## Examples
///
/// ```gleam
/// assert project_relay_outbox.follow(outbox, state, state, 9, 0) == outbox
/// ```
pub fn follow(
  outbox: Outbox,
  before: State,
  after: State,
  seq: Int,
  at_ms: Int,
) -> Outbox {
  // A message moves only when it does or when its ticket does.
  use <- bool.guard(
    when: before.triggers == after.triggers && before.tickets == after.tickets,
    return: outbox,
  )

  // One event can move several messages, such as those of a ticket that ended.
  // The order among them is a function of the messages, so that a replay gives
  // each item the place it had.
  let made =
    dict.values(after.triggers)
    |> list.filter_map(fn(stored) {
      use about <- result.map(followed(stored))
      #(stored.trigger, about, steps_between(before, after, stored))
    })
    |> list.sort(fn(a, b) {
      int.compare({ a.0 }.at_ms, { b.0 }.at_ms)
      |> order.break_tie(string.compare({ a.0 }.id.value, { b.0 }.id.value))
    })
    |> list.flat_map(fn(found) {
      list.map(found.2, fn(step) { #(found.1, step) })
    })
    |> list.index_map(fn(found, place) {
      Item(
        id: Id(seq:, place:),
        at_ms:,
        about: found.0,
        content: Progress(found.1),
      )
    })

  Outbox(..outbox, items: list.append(list.reverse(made), outbox.items))
}

/// The message whose progress is reported, or nothing for one whose isn't. A
/// room is full of talk that nobody meant for the agent, and a follower of a
/// ticket's thread hands all of it to the worker. So only a message that was said
/// to the agent is reported on, and one that opened a ticket without being.
fn followed(stored: state.TriggerRecord) -> Result(About, Nil) {
  // A message that was not addressed counts once the router made it work.
  let asked = case stored.trigger.inputs.addressing, stored.fate {
    model.Addressed, _ -> True
    model.Unaddressed, state.Decided(state.Accepted(_)) -> True
    model.Unaddressed, _ -> False
  }

  use <- bool.guard(when: !asked, return: Error(Nil))
  about(stored.trigger)
}

/// A message's names as the relay gave them, or nothing for a message that no
/// relay brought.
fn about(trigger: model.Trigger) -> Result(About, Nil) {
  let source = trigger.source.value
  use request <- result.try(project_relay.unscoped(source, trigger.id.value))
  use thread <- result.map(project_relay.unscoped(source, trigger.thread.value))
  About(source:, request:, thread:)
}

/// The steps from where a message stood to where it stands. A message that was
/// taken into a ticket which ended in the same event took both.
fn steps_between(
  before: State,
  after: State,
  stored: state.TriggerRecord,
) -> List(Step) {
  let was =
    dict.get(before.triggers, stored.trigger.id)
    |> result.map(standing(before, _))
    |> result.unwrap(Undecided)

  // Once a message is a ticket's work only the ticket moves, and one that had
  // ended and ends in another way has nothing new to tell whoever asked. A person
  // can queue a declined message again. The room hears of that when the message is
  // decided anew, and not before.
  case was, standing(after, stored) {
    Undecided, TurnedDown -> [Declined]
    Undecided, StoppedOne(ticket:) -> [Stopped(ticket)]
    Undecided, OnTicket(first:, ended: None, ..) -> [first]
    Undecided, OnTicket(first:, ticket:, ended: Some(ending)) -> [
      first,
      Ended(ticket, ending),
    ]
    OnTicket(ended: None, ..), OnTicket(ticket:, ended: Some(ending), ..) -> [
      Ended(ticket, ending),
    ]
    OnTicket(ended: Some(_), ..), OnTicket(ticket:, ended: None, ..) -> [
      Reopened(ticket),
    ]
    OnTicket(..), _
    | TurnedDown, _
    | WasAnswered, _
    | StoppedOne(_), _
    | Undecided, WasAnswered
    | Undecided, Undecided
    -> []
  }
}

/// Where a message stands in a state.
fn standing(current: State, stored: state.TriggerRecord) -> Standing {
  case stored.fate {
    state.Decided(state.Accepted(ticket:)) ->
      on_ticket(current, Opened(ticket.value), ticket)
    state.Decided(state.Attached(ticket:))
    | state.Decided(state.Delivered(ticket:))
    | state.Decided(state.Resumed(ticket:)) ->
      on_ticket(current, Joined(ticket.value), ticket)
    state.Decided(state.StoppedTicket(ticket:)) -> StoppedOne(ticket.value)
    state.Decided(state.Ignored)
    | state.Decided(state.Shed)
    | state.Decided(state.WouldAccept)
    | state.Decided(state.RecordedOnly) -> TurnedDown
    state.Decided(state.Answered) -> WasAnswered

    // A held or an unrouted message waits for a person, who may still give it to
    // the router. The project's own message is not one anybody asked for.
    state.Awaiting
    | state.Offered
    | state.Decided(state.Held(_))
    | state.Decided(state.Unrouted(_))
    | state.Decided(state.OwnMessage) -> Undecided
  }
}

/// Where a message that is the work of this ticket stands. A ticket the state
/// no longer holds reads as open, and nothing about it changes any more.
fn on_ticket(current: State, first: Step, id: model.TicketId) -> Standing {
  let outcome =
    dict.get(current.tickets, id)
    |> result.map(fn(ticket) { ticket.outcome })
    |> result.unwrap(None)

  OnTicket(
    first:,
    ticket: id.value,
    ended: option.map(outcome, fn(outcome) {
      case outcome {
        model.Merged -> Done
        model.Closed | model.Abandoned | model.StoppedByPerson -> ClosedWithout
      }
    }),
  )
}

// --- replies ------------------------------------------------------------------

/// The key of the draft that a reply written at line `seq` becomes. It sorts by
/// the line, as a held GitHub reply's does.
///
/// ## Examples
///
/// ```gleam
/// assert project_relay_outbox.draft_key(7, "r~chat~42") == "000000000007:r~chat~42"
/// ```
pub fn draft_key(seq: Int, subject: String) -> String {
  string.pad_start(int.to_string(seq), 12, "0") <> ":" <> subject
}

/// The outbox after the router wrote a reply at line `seq`. A reply to a message
/// that no relay brought changes nothing here.
///
/// ## Examples
///
/// ```gleam
/// // project_relay_outbox.replied(outbox, state, "r~chat~42", "clarify", "Which?", 7, now)
/// // -> an outbox whose draft has the key `draft_key(7, "r~chat~42")`
/// ```
pub fn replied(
  outbox: Outbox,
  current: State,
  subject: String,
  purpose: String,
  text: String,
  seq: Int,
  at_ms: Int,
) -> Outbox {
  let found = {
    use stored <- result.try(dict.get(
      current.triggers,
      model.TriggerId(subject),
    ))
    about(stored.trigger)
  }

  // It starts as a draft in every case. A reply that need not wait is released
  // by a line of its own, so the ledger says that it was.
  case found {
    Error(Nil) -> outbox
    Ok(about) -> {
      let key = draft_key(seq, subject)
      let draft = Draft(key:, at_ms:, about:, purpose:, text:)
      Outbox(..outbox, drafts: [draft, ..outbox.drafts])
    }
  }
}

/// The outbox after the ruling on a draft at line `seq`. A draft that was sent
/// becomes the newest item. A ruling on none changes nothing.
///
/// The ruling on an answer is also when the message's own step is known. The room
/// has the answer once it is sent, and gets nothing when it is dropped, which is
/// what `Declined` says. A message that was queued again meanwhile is decided anew
/// and gets the step of that decision.
///
/// ## Examples
///
/// ```gleam
/// // project_relay_outbox.settled(outbox, state, key, project_records.SendReply, 9, now)
/// ```
pub fn settled(
  outbox: Outbox,
  current: State,
  key: String,
  ruling: ReplyRuling,
  seq: Int,
  at_ms: Int,
) -> Outbox {
  use <- bool.lazy_guard(
    when: project_starts.waits_under(outbox.started, key),
    return: fn() { start_settled(outbox, key, ruling, seq, at_ms) },
  )
  let #(named, drafts) =
    list.partition(outbox.drafts, fn(draft) { draft.key == key })

  // Only what the owner lets go gets an id, so a relay cannot count what waits.
  case named, ruling {
    [draft, ..], SendReply -> {
      let content = Reply(purpose: draft.purpose, text: draft.text)
      let item = Item(id: Id(seq, 0), at_ms:, about: draft.about, content:)
      let step = settling(current, draft, Answered, Id(seq, 1), at_ms)
      let items = list.append(step, [item, ..outbox.items])
      Outbox(..outbox, items:, drafts:)
    }
    [draft, ..], DiscardReply -> {
      let step = settling(current, draft, Declined, Id(seq, 0), at_ms)
      Outbox(..outbox, items: list.append(step, outbox.items), drafts:)
    }
    [], _ -> Outbox(..outbox, drafts:)
  }
}

/// The outbox after the ruling on a thread or a hand-off that waited. One that is
/// let go becomes the newest item, as a reply does.
fn start_settled(
  outbox: Outbox,
  key: String,
  ruling: ReplyRuling,
  seq: Int,
  at_ms: Int,
) -> Outbox {
  // Only what is let go gets an id, as with a draft.
  case ruling, project_starts.released(outbox.started, key) {
    SendReply, Ok(#(source, post, started)) -> {
      let item = NewThread(id: Id(seq, 0), at_ms:, source:, post:)
      Outbox(..outbox, items: [item, ..outbox.items], started:)
    }
    SendReply, Error(Nil) -> outbox
    DiscardReply, _ ->
      Outbox(..outbox, started: project_starts.dropped(outbox.started, key))
  }
}

/// The relay an item is for.
///
/// ## Examples
///
/// ```gleam
/// // project_relay_outbox.source_of(item) == "chat"
/// ```
pub fn source_of(item: Item) -> String {
  case item {
    Item(about:, ..) -> about.source
    NewThread(source:, ..) -> source
  }
}

/// The step that the ruling on a draft takes its message through: one for an
/// answer to a message that still stands as answered, and none otherwise.
fn settling(
  current: State,
  draft: Draft,
  step: Step,
  id: Id,
  at_ms: Int,
) -> List(Item) {
  let subject =
    project_relay.trigger_id(draft.about.source, draft.about.request)
  let stands =
    dict.get(current.triggers, subject)
    |> result.map(standing(current, _))

  // The other purposes leave the message where it was.
  case draft.purpose == project_records.answer_purpose, stands {
    True, Ok(WasAnswered) -> [
      Item(id:, at_ms:, about: draft.about, content: Progress(step)),
    ]
    True, _ | False, _ -> []
  }
}

/// The draft under a key.
///
/// ## Examples
///
/// ```gleam
/// assert project_relay_outbox.draft(project_relay_outbox.empty, "k") == Error(Nil)
/// ```
pub fn draft(outbox: Outbox, key: String) -> Result(Draft, Nil) {
  list.find(outbox.drafts, fn(draft) { draft.key == key })
}

/// Whether a reply's text fits an item. A text that does not is refused before
/// it is written, so a relay never has to post half of one.
///
/// ## Examples
///
/// ```gleam
/// assert project_relay_outbox.fits("which one?")
/// ```
pub fn fits(text: String) -> Bool {
  string.byte_size(json.to_string(json.String(text))) <= max_text_bytes
}

// --- reading ------------------------------------------------------------------

/// The oldest of a relay's items after `after`, as many as fit.
///
/// ## Examples
///
/// ```gleam
/// assert project_relay_outbox.page(
///     project_relay_outbox.empty,
///     "chat",
///     project_relay_outbox.start,
///   )
///   == project_relay_outbox.Page([], project_relay_outbox.NoMore)
/// ```
pub fn page(outbox: Outbox, source: String, after: Id) -> Page {
  list.filter(outbox.items, fn(item) {
    source_of(item) == source && compare(item.id, after) == order.Gt
  })
  |> list.reverse
  |> fill([], 0, 0)
}

/// Takes items while the page has room for them.
fn fill(
  waiting: List(Item),
  taken: List(Item),
  count: Int,
  bytes: Int,
) -> Page {
  // What is left over is there when the relay asks after the last item taken.
  case waiting {
    [] -> Page(items: list.reverse(taken), rest: NoMore)
    [next, ..others] -> {
      let size = bytes + string.byte_size(json.to_string(item_json(next))) + 1

      // The first item always fits, by the bound on a text.
      case count >= page_items || size > page_bytes, taken {
        True, [_, ..] -> Page(items: list.reverse(taken), rest: More)
        True, [] | False, _ -> fill(others, [next, ..taken], count + 1, size)
      }
    }
  }
}

/// The outbox once a relay has stored everything up to `through`. It is the same
/// outbox when it already had, and then there is nothing to write.
///
/// ## Examples
///
/// ```gleam
/// assert project_relay_outbox.confirmed(outbox, "chat", project_relay_outbox.start)
///   == outbox
/// ```
pub fn confirmed(outbox: Outbox, source: String, through: Id) -> Outbox {
  let items =
    list.filter(outbox.items, fn(item) {
      source_of(item) != source || compare(item.id, through) == order.Gt
    })
  Outbox(..outbox, items:)
}

/// Orders two ids as they were given out.
///
/// ## Examples
///
/// ```gleam
/// assert project_relay_outbox.compare(Id(9, 0), Id(10, 0)) == order.Lt
/// ```
pub fn compare(a: Id, b: Id) -> Order {
  int.compare(a.seq, b.seq)
  |> order.break_tie(int.compare(a.place, b.place))
}

/// An id as a relay stores it.
///
/// ## Examples
///
/// ```gleam
/// assert project_relay_outbox.id_text(Id(418, 0)) == "418-0"
/// ```
pub fn id_text(id: Id) -> String {
  int.to_string(id.seq) <> "-" <> int.to_string(id.place)
}

/// Reads an id back. The empty text is the start, which a relay that has stored
/// nothing sends.
///
/// ## Examples
///
/// ```gleam
/// assert project_relay_outbox.parse_id("418-0") == Ok(Id(418, 0))
/// assert project_relay_outbox.parse_id("") == Ok(project_relay_outbox.start)
/// ```
pub fn parse_id(text: String) -> Result(Id, Nil) {
  use <- bool.guard(when: text == "", return: Ok(start))
  use #(seq, place) <- result.try(string.split_once(text, "-"))
  use seq <- result.try(int.parse(seq))
  use place <- result.try(int.parse(place))
  let id = Id(seq:, place:)

  // Only the one spelling an id was given out in is that id.
  case id_text(id) == text && seq > 0 && place >= 0 {
    True -> Ok(id)
    False -> Error(Nil)
  }
}

/// An item as a relay reads it.
///
/// ## Examples
///
/// ```gleam
/// // project_relay_outbox.item_json(item)
/// // -> {"id":"418-0","kind":"progress","request_id":"42","thread":"7",...}
/// ```
pub fn item_json(item: Item) -> JsonValue {
  // Only an item about a message has the message's names.
  let #(about, kind, fields) = case item {
    NewThread(post:, ..) -> #(None, "post", post_fields(post))
    Item(about:, content:, ..) -> {
      let #(kind, fields) = content_fields(content)
      #(Some(about), kind, fields)
    }
  }

  json.Object([
    #("id", json.String(id_text(item.id))),
    #("kind", json.String(kind)),
    #("request_id", nullable(option.map(about, fn(about) { about.request }))),
    #("thread", nullable(option.map(about, fn(about) { about.thread }))),
    #("at_ms", json.Int(item.at_ms)),
    ..fields
  ])
}

/// A new thread's own fields. `post` is the id the relay posts it under once.
fn post_fields(post: project_starts.Post) -> List(#(String, JsonValue)) {
  let #(purpose, to) = project_starts.kind_words(post.kind)
  [
    #("post", json.String(post.id)),
    #("purpose", json.String(purpose)),
    #("to", nullable(to)),
    #("title", json.String(post.title)),
    #("text", json.String(post.text)),
    #("about", nullable(post.about)),
    ..plan_fields(post.kind)
  ]
}

/// What only a team has: how long it is wanted, and who is to be in it.
fn plan_fields(kind: project_starts.Kind) -> List(#(String, JsonValue)) {
  case project_starts.plan_of(kind) {
    None -> []
    Some(#(hours, parts)) -> [
      #("hours", json.Int(hours)),
      #(
        "members",
        json.Array(
          list.map(parts, fn(part) {
            json.Object([
              #("part", json.String(part.part)),
              #("job", json.String(part.job)),
              #("tokens", json.Int(part.tokens)),
            ])
          }),
        ),
      ),
    ]
  }
}

/// The kind of an item about a message, and the fields that kind has.
fn content_fields(content: Content) -> #(String, List(#(String, JsonValue))) {
  // Each kind has its own fields beside those every item has.
  case content {
    Reply(purpose:, text:) -> #("reply", [
      #("purpose", json.String(purpose)),
      #("text", json.String(text)),
    ])
    Progress(step:) -> {
      let #(word, ticket, outcome) = step_words(step)
      #("progress", [
        #("step", json.String(word)),
        #("ticket", nullable(ticket)),
        #("outcome", nullable(outcome)),
      ])
    }
  }
}

fn nullable(text: Option(String)) -> JsonValue {
  option.map(text, json.String) |> option.unwrap(json.Null)
}

/// A step's word, its ticket and how the ticket ended.
fn step_words(step: Step) -> #(String, Option(String), Option(String)) {
  case step {
    Opened(ticket:) -> #("opened", Some(ticket), None)
    Joined(ticket:) -> #("joined", Some(ticket), None)
    Declined -> #("declined", None, None)
    Answered -> #("answered", None, None)
    Stopped(ticket:) -> #("stopped", Some(ticket), None)
    Ended(ticket:, ending: Done) -> #("ended", Some(ticket), Some("done"))
    Ended(ticket:, ending: ClosedWithout) -> #(
      "ended",
      Some(ticket),
      Some("closed"),
    )
    Reopened(ticket:) -> #("reopened", Some(ticket), None)
  }
}

/// The step a word, a ticket and an outcome stand for.
fn step_of(
  word: String,
  ticket: Option(String),
  outcome: Option(String),
) -> Result(Step, Nil) {
  case word, ticket, outcome {
    "opened", Some(ticket), None -> Ok(Opened(ticket))
    "joined", Some(ticket), None -> Ok(Joined(ticket))
    "declined", None, None -> Ok(Declined)
    "answered", None, None -> Ok(Answered)
    "stopped", Some(ticket), None -> Ok(Stopped(ticket))
    "ended", Some(ticket), Some("done") -> Ok(Ended(ticket, Done))
    "ended", Some(ticket), Some("closed") -> Ok(Ended(ticket, ClosedWithout))
    "reopened", Some(ticket), None -> Ok(Reopened(ticket))
    _, _, _ -> Error(Nil)
  }
}

// --- compaction ---------------------------------------------------------------

/// What outlives a compaction: what was made since `cutoff_ms`, and of that the
/// newest `max_kept` items of each relay and drafts. A relay that stops asking
/// must not grow the project's snapshot for good.
///
/// ## Examples
///
/// ```gleam
/// assert project_relay_outbox.kept(project_relay_outbox.empty, 0)
///   == project_relay_outbox.empty
/// ```
pub fn kept(outbox: Outbox, cutoff_ms: Int) -> Outbox {
  let recent = list.filter(outbox.items, fn(item) { item.at_ms >= cutoff_ms })
  let items =
    list.map(recent, source_of)
    |> list.unique
    |> list.flat_map(fn(source) {
      list.filter(recent, fn(item) { source_of(item) == source })
      |> list.take(max_kept)
    })
    |> list.sort(fn(a, b) { compare(b.id, a.id) })
  let drafts =
    list.filter(outbox.drafts, fn(draft) { draft.at_ms >= cutoff_ms })
    |> list.take(max_kept)
  let started = project_starts.kept(outbox.started, cutoff_ms, max_kept)
  Outbox(items:, drafts:, started:)
}

/// Writes the outbox for the snapshot document.
///
/// ## Examples
///
/// ```gleam
/// // project_relay_outbox.encode(outbox)
/// ```
pub fn encode(outbox: Outbox) -> wire.Json {
  wire.object([
    #("items", wire.array(outbox.items, encode_item)),
    #("drafts", wire.array(outbox.drafts, encode_draft)),
    #("started", wire.array(outbox.started, project_starts.encode)),
  ])
}

/// Writes an item. The kinds are told apart by their fields when it is read.
fn encode_item(item: Item) -> wire.Json {
  // A new thread has no message, so it names its relay itself.
  let #(kind, fields) = case item {
    Item(about:, content:, ..) -> #("about", [
      #("about", encode_about(about)),
      ..encode_content(content)
    ])
    NewThread(source:, post:, ..) -> #("post", encode_post(source, post))
  }

  wire.object([
    #("kind", wire.string(kind)),
    #("seq", wire.int(item.id.seq)),
    #("place", wire.int(item.id.place)),
    #("at_ms", wire.int(item.at_ms)),
    ..fields
  ])
}

/// Writes a new thread's fields.
fn encode_post(
  source: String,
  post: project_starts.Post,
) -> List(#(String, wire.Json)) {
  let #(purpose, to) = project_starts.kind_words(post.kind)
  [
    #("source", wire.string(source)),
    #("post", wire.string(post.id)),
    #("purpose", wire.string(purpose)),
    #("to", wire.nullable(to, wire.string)),
    #("title", wire.string(post.title)),
    #("text", wire.string(post.text)),
    #("on", wire.nullable(post.about, wire.string)),
    ..project_starts.plan_fields(post.kind)
  ]
}

/// Writes what an item says of its message, a step in the words a relay reads.
fn encode_content(content: Content) -> List(#(String, wire.Json)) {
  // A step is kept in the words a relay reads.
  case content {
    Reply(purpose:, text:) -> [
      #("purpose", wire.string(purpose)),
      #("text", wire.string(text)),
    ]
    Progress(step:) -> {
      let #(word, ticket, outcome) = step_words(step)
      [
        #("step", wire.string(word)),
        #("ticket", wire.nullable(ticket, wire.string)),
        #("outcome", wire.nullable(outcome, wire.string)),
      ]
    }
  }
}

/// Writes a draft, whose text and names are all that is left of it once the
/// lines are gone.
fn encode_draft(draft: Draft) -> wire.Json {
  wire.object([
    #("key", wire.string(draft.key)),
    #("at_ms", wire.int(draft.at_ms)),
    #("about", encode_about(draft.about)),
    #("purpose", wire.string(draft.purpose)),
    #("text", wire.string(draft.text)),
  ])
}

/// Writes a message's names.
fn encode_about(about: About) -> wire.Json {
  wire.object([
    #("source", wire.string(about.source)),
    #("request", wire.string(about.request)),
    #("thread", wire.string(about.thread)),
  ])
}

/// Reads the outbox of a snapshot document.
///
/// ## Examples
///
/// ```gleam
/// // decode.field("relays", project_relay_outbox.decoder())
/// ```
pub fn decoder() -> decode.Decoder(Outbox) {
  use items <- decode.field("items", decode.list(item_decoder()))
  use drafts <- decode.field("drafts", decode.list(draft_decoder()))

  // A snapshot from before the router could start anything has none.
  use started <- decode.optional_field(
    "started",
    [],
    decode.list(project_starts.decoder()),
  )
  decode.success(Outbox(items:, drafts:, started:))
}

/// Reads an item `encode_item` wrote.
fn item_decoder() -> decode.Decoder(Item) {
  use seq <- decode.field("seq", decode.int)
  use place <- decode.field("place", decode.int)
  use at_ms <- decode.field("at_ms", decode.int)
  let id = Id(seq:, place:)

  // An item written before there were two kinds is about a message.
  use kind <- decode.optional_field("kind", "about", decode.string)

  // The kind says which fields follow.
  case kind {
    "post" -> {
      use source <- decode.field("source", decode.string)
      use post <- decode.then(post_decoder())
      decode.success(NewThread(id:, at_ms:, source:, post:))
    }
    _ -> {
      use about <- decode.field("about", about_decoder())
      use content <- decode.then(
        decode.one_of(progress_decoder(), or: [reply_decoder()]),
      )
      decode.success(Item(id:, at_ms:, about:, content:))
    }
  }
}

/// Reads what `encode_post` wrote.
fn post_decoder() -> decode.Decoder(project_starts.Post) {
  use id <- decode.field("post", decode.string)
  use kind <- decode.then(project_starts.kind_decoder("purpose"))
  use title <- decode.field("title", decode.string)
  use text <- decode.field("text", decode.string)
  use about <- decode.field("on", decode.optional(decode.string))
  decode.success(project_starts.Post(id:, kind:, title:, text:, about:))
}

/// Reads a step from its word, its ticket and how that ended.
fn progress_decoder() -> decode.Decoder(Content) {
  use word <- decode.field("step", decode.string)
  use ticket <- decode.field("ticket", decode.optional(decode.string))
  use outcome <- decode.field("outcome", decode.optional(decode.string))

  // A step this build does not know fails the document, as an unknown kind of
  // conversation entry does.
  case step_of(word, ticket, outcome) {
    Ok(step) -> decode.success(Progress(step))
    Error(Nil) -> decode.failure(Progress(Declined), "a step of a message")
  }
}

fn reply_decoder() -> decode.Decoder(Content) {
  use purpose <- decode.field("purpose", decode.string)
  use text <- decode.field("text", decode.string)
  decode.success(Reply(purpose:, text:))
}

/// Reads a draft `encode_draft` wrote.
fn draft_decoder() -> decode.Decoder(Draft) {
  use key <- decode.field("key", decode.string)
  use at_ms <- decode.field("at_ms", decode.int)
  use about <- decode.field("about", about_decoder())
  use purpose <- decode.field("purpose", decode.string)
  use text <- decode.field("text", decode.string)
  decode.success(Draft(key:, at_ms:, about:, purpose:, text:))
}

fn about_decoder() -> decode.Decoder(About) {
  use source <- decode.field("source", decode.string)
  use request <- decode.field("request", decode.string)
  use thread <- decode.field("thread", decode.string)
  decode.success(About(source:, request:, thread:))
}
