//// The threads and hand-offs a project's router starts in a relay's room
//// (protocol-change/160).
////
//// Until now the router only answered. A thread of its own lets it ask the room
//// something the owner needs, and a hand-off gives one listed agent a piece of
//// work, which that agent's own project may take or leave. Both are a model's
//// words that nobody asked for, so the owner's table decides whether they wait to
//// be read (`starts`), and a run that has read somebody else's message starts
//// nothing (`project/asking`).
////
//// This module is the list of what was started, as a value the ledger's lines
//// fold into, and the rules on it. `project_relay_outbox` holds the list, because
//// a released one becomes an item there.
////
//// ## Where one stands
////
//// A start is `Held` until the owner rules on it, or `Sent` at once where the
//// table allows it. From then on only the relay knows more, and it reports with
//// `projects.relay_outcome`. A relay reports at least once, so an outcome counts
//// only when it moves the start forward: a repeat, and an old report that comes
//// late, change nothing. `Over` is the end, and the router is told of it once.
////
//// ## Flow
////
//// `startable` → `written` → `released` → `moved` → `untold` → `told`
////
//// 1. `startable` checks a new one against the owner's lists and the bounds. When the
////    run has read somebody else's words, `open_to_others` is asked first.
//// 2. `written` adds it, and `released` lets it go, or `dropped` drops it.
//// 3. `moved` applies what the relay reports, and `heard` remembers which messages
////    came back about it.
//// 4. `untold` is what the router has still to hear, and `told` that it has.

import client/project_sources.{type Relay}
import gleam/bool
import gleam/dynamic/decode
import gleam/int
import gleam/json as wire
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// The most characters of a title.
pub const max_title_chars = 120

/// The most characters of the text.
pub const max_text_chars = 4000

/// The most that wait for the owner at once. More would be a queue nobody reads.
pub const max_held = 5

/// The most a relay is given in 24 hours before the router may no longer start one in
/// a run that has read somebody else's words. Two agents that open a thread for each
/// other's threads would otherwise go on for as long as the room lets them.
pub const max_open_a_day = 20

const day_ms = 86_400_000

/// The most messages that are remembered as answers to one. A message is looked up
/// soon after it arrives, and an old one only loses the pointer.
const max_heard = 50

/// What is started, and for whom.
pub type Kind {
  /// A thread for the room, or for one person or agent in it.
  Thread(
    /// Whom it is meant for, or nobody in particular.
    to: Option(String),
  )

  /// A piece of work for one agent.
  HandOff(
    /// The agent.
    to: String,
  )

  /// A team of the project's own, which its owner is asked for in the room
  /// (protocol-change/166). `IsAccepted` says that the owner signed, and `WasClosed` that
  /// it is over or was not wanted.
  Team(
    /// How long it is wanted, in hours.
    hours: Int,
    /// Who is to be in it.
    parts: List(Part),
  )
}

/// One member of a team that is asked for. The relay finds a name that ends in `part`, and
/// a key for it, before it asks.
pub type Part {
  Part(
    /// The part it plays.
    part: String,
    /// All of its job, in one line.
    job: String,
    /// The most tokens it may use.
    tokens: Int,
  )
}

/// Why a relay did not post one.
pub type Reason {
  /// The room's limit is reached, on new threads or on posts.
  AtItsLimit

  /// Too much already waits for whoever it is meant for.
  TooMuchWaits

  /// Agents are paused there.
  IsPaused

  /// The room knows nobody of that name.
  NobodyByThatName

  /// The room does not let this agent do it.
  NotLetThere
}

/// How one ended.
pub type Ending {
  /// The work that was handed over is done.
  WasDone

  /// The thread was closed.
  WasClosed

  /// The agent did not take the work.
  WasDeclined

  /// It was never posted.
  WasRefused(
    /// Why.
    reason: Reason,
  )
}

/// What a relay reports of one.
pub type Outcome {
  /// It is in the room.
  IsPosted

  /// The agent took the work.
  IsAccepted

  /// It is over.
  HasEnded(
    /// How.
    ending: Ending,
  )
}

/// Where a start stands.
pub type Stage {
  /// It waits for the owner.
  Held(
    /// The key the owner's ruling names.
    key: String,
    /// The text, which goes with the item once it is released.
    text: String,
  )

  /// The owner dropped it.
  Dropped

  /// The relay may read it.
  Sent

  /// It is in the room.
  Posted

  /// The agent took the work.
  Accepted

  /// It is over.
  Over(
    /// How it ended.
    ending: Ending,
    /// Whether the router has heard.
    news: News,
  )
}

/// Whether the router knows how a start ended.
pub type News {
  /// It has still to be told.
  Untold

  /// It was told.
  Told
}

/// One thread or hand-off.
pub type Started {
  Started(
    /// Its id, which the relay keeps so that it is posted once.
    id: String,
    /// The relay it is for.
    source: String,
    /// What it is and for whom.
    kind: Kind,
    /// Its title.
    title: String,
    /// The relay's id of the message that led to it.
    about: Option(String),
    /// When it was written, in Unix milliseconds.
    at_ms: Int,
    /// Where it stands.
    stage: Stage,
    /// Who the relay named in its last report.
    by: Option(String),
    /// The triggers of messages that came back about it, newest first.
    heard: List(String),
  )
}

/// What the relay is given to post.
pub type Post {
  Post(
    /// The start's id.
    id: String,
    /// What it is and for whom.
    kind: Kind,
    /// The title.
    title: String,
    /// The text. A model wrote it, as it did the title.
    text: String,
    /// The relay's id of the message that led to it.
    about: Option(String),
  )
}

/// Why a report changed nothing.
pub type Unmoved {
  /// The project never sent such a one, or has forgotten it.
  NotKnown

  /// The project already knows this, or something later.
  NothingNew
}

/// Whether a run that has read somebody else's words may start this at a relay
/// (protocol-change/168). The owner's table has to say so, and the day must have room.
/// Every start at the relay counts, whoever led to it. The thread names whom it is for,
/// so that it can't answer a stranger by way of the whole room. A team is never one of them: it
/// spends the owner's money, so only the owner's word leads to one.
///
/// ## Examples
///
/// ```gleam
/// // project_starts.open_to_others([], relay, project_starts.Thread(None), now)
/// // -> Error(..), unless the relay's table says `starts = "open"`
/// ```
pub fn open_to_others(
  started: List(Started),
  relay: Relay,
  kind: Kind,
  now_ms: Int,
) -> Result(Nil, String) {
  let today =
    list.count(started, fn(start) {
      start.source == relay.name && start.at_ms > now_ms - day_ms
    })

  // Only the owner's word `open` lets it through, and then only for a name on the lists.
  // A thread for the whole room could answer a stranger whom the host lets nobody answer.
  case relay.starts, kind {
    project_sources.StartsOpen, Thread(to: Some(_))
    | project_sources.StartsOpen, HandOff(..)
      if today < max_open_a_day
    -> Ok(Nil)
    project_sources.StartsOpen, Thread(to: Some(_))
    | project_sources.StartsOpen, HandOff(..)
    ->
      Error(
        "you have started "
        <> int.to_string(max_open_a_day)
        <> " in a day at `"
        <> relay.name
        <> "`; until there is room, start one only when the owner asks",
      )
    project_sources.StartsOpen, Thread(to: None) ->
      Error(
        "you have read a message from somebody other than the owner in this "
        <> "run, so a thread has to name in `to` whom it is for",
      )
    project_sources.StartsOpen, Team(..)
    | project_sources.StartsNothing, _
    | project_sources.StartsWait, _
    | project_sources.StartsGo, _
    ->
      Error(
        "you have read a message from somebody other than the owner in this "
        <> "run, and only the owner or you yourself may start something. Ask "
        <> "the owner with `say` if it is worth it",
      )
  }
}

/// Whether the router may start this at a relay, or why not.
///
/// ## Examples
///
/// ```gleam
/// // project_starts.startable([], relay, project_starts.HandOff("stranger"), "t", "x")
/// // -> Error("`stranger` is not one of the agents of `room`")
/// ```
pub fn startable(
  started: List(Started),
  relay: Relay,
  kind: Kind,
  title: String,
  text: String,
) -> Result(Nil, String) {
  let held = list.count(started, is_held)
  let waits = relay.starts == project_sources.StartsWait

  let size = string.length(text)

  // Each refusal says what the router can do about it.
  case
    relay.starts,
    is_named(relay, kind),
    title_fits(title),
    string.trim(text) != "" && size <= max_text_chars,
    waits && held >= max_held
  {
    project_sources.StartsNothing, _, _, _, _ ->
      Error(
        "the owner does not let you start anything at `" <> relay.name <> "`",
      )
    _, Error(words), _, _, _ -> Error(words)
    _, _, False, _, _ ->
      Error(
        "a title is one line of 1 to "
        <> int.to_string(max_title_chars)
        <> " characters",
      )
    _, _, _, False, _ ->
      Error(
        "the text is 1 to " <> int.to_string(max_text_chars) <> " characters",
      )
    _, _, _, _, True ->
      Error(
        int.to_string(max_held)
        <> " already wait for the owner; wait until they rule on one",
      )
    _, Ok(Nil), True, True, False -> Ok(Nil)
  }
}

/// Whether the owner's lists have whoever it is meant for.
fn is_named(relay: Relay, kind: Kind) -> Result(Nil, String) {
  case kind {
    Thread(to: None) -> Ok(Nil)
    Thread(to: Some(name)) ->
      case list.contains(relay.allow, name) || list.contains(relay.bots, name) {
        True -> Ok(Nil)
        False ->
          Error("nobody on the lists of `" <> relay.name <> "` has that name")
      }
    HandOff(to:) ->
      case list.contains(relay.bots, to) {
        True -> Ok(Nil)
        False -> Error("no agent of `" <> relay.name <> "` has that name")
      }
    Team(parts:, ..) -> is_wanted(relay, parts)
  }
}

/// Whether the owner's table lets the router ask for a team of this size.
fn is_wanted(relay: Relay, parts: List(Part)) -> Result(Nil, String) {
  let size = list.length(parts)

  // Without the key the router was not told of teams, and asks from an old prompt.
  case relay.team_size {
    0 -> Error("the owner lets you have no team at `" <> relay.name <> "`")
    most if size > most ->
      Error(
        "the owner lets you have at most "
        <> int.to_string(most)
        <> " members at `"
        <> relay.name
        <> "`",
      )
    _ -> Ok(Nil)
  }
}

fn title_fits(title: String) -> Bool {
  string.trim(title) != ""
  && string.length(title) <= max_title_chars
  && !string.contains(title, "\n")
  && !string.contains(title, "\r")
}

fn is_held(start: Started) -> Bool {
  case start.stage {
    Held(..) -> True
    Dropped | Sent | Posted | Accepted | Over(..) -> False
  }
}

/// The id of a start written at a ledger line. A line's number comes once in a
/// ledger and the time tells two ledgers apart, so a project that is made anew
/// never gives a relay an id it has already posted under.
///
/// ## Examples
///
/// ```gleam
/// assert project_starts.id_at(1_735_560_000_000, 418) == "p-1735560000000-418"
/// ```
pub fn id_at(at_ms: Int, seq: Int) -> String {
  "p-" <> int.to_string(at_ms) <> "-" <> int.to_string(seq)
}

/// The list with one more, which waits under `key`. One that need not wait is let
/// go by a line of its own.
///
/// ## Examples
///
/// ```gleam
/// // project_starts.written([], post, "room", "000000000007:p-1-7", 0)
/// ```
pub fn written(
  started: List(Started),
  post: Post,
  source: String,
  key: String,
  at_ms: Int,
) -> List(Started) {
  [
    Started(
      id: post.id,
      source:,
      kind: post.kind,
      title: post.title,
      about: post.about,
      at_ms:,
      stage: Held(key:, text: post.text),
      by: None,
      heard: [],
    ),
    ..started
  ]
}

/// Whether one waits under this key.
///
/// ## Examples
///
/// ```gleam
/// assert !project_starts.waits_under([], "k")
/// ```
pub fn waits_under(started: List(Started), key: String) -> Bool {
  list.any(started, held_under(_, key))
}

fn held_under(start: Started, key: String) -> Bool {
  case start.stage {
    Held(key: own, ..) -> own == key
    Dropped | Sent | Posted | Accepted | Over(..) -> False
  }
}

/// The list after the one that waits under `key` was let go, with its relay and
/// what that is to post. Nothing waits there a second time.
///
/// ## Examples
///
/// ```gleam
/// assert project_starts.released([], "k") == Error(Nil)
/// ```
pub fn released(
  started: List(Started),
  key: String,
) -> Result(#(String, Post, List(Started)), Nil) {
  let found =
    list.find_map(started, fn(start) {
      case start.stage {
        Held(key: own, text:) if own == key ->
          Ok(#(
            start.source,
            Post(
              id: start.id,
              kind: start.kind,
              title: start.title,
              text:,
              about: start.about,
            ),
          ))
        Held(..) | Dropped | Sent | Posted | Accepted | Over(..) -> Error(Nil)
      }
    })

  // The text goes with the item, and the list needs it no more.
  case found {
    Ok(#(source, post)) -> Ok(#(source, post, put_at(started, key, Sent)))
    Error(Nil) -> Error(Nil)
  }
}

/// The list after the owner dropped the one that waits under `key`.
///
/// ## Examples
///
/// ```gleam
/// assert project_starts.dropped([], "k") == []
/// ```
pub fn dropped(started: List(Started), key: String) -> List(Started) {
  put_at(started, key, Dropped)
}

fn put_at(started: List(Started), key: String, stage: Stage) -> List(Started) {
  use start <- list.map(started)
  use <- bool.guard(when: !held_under(start, key), return: start)
  Started(..start, stage:)
}

/// The list after a relay's report, or why it changes nothing. Only the relay that
/// was given a start may report on it, and it hears nothing of any other.
///
/// ## Examples
///
/// ```gleam
/// assert project_starts.moved([], "room", "p-1-1", project_starts.IsPosted, option.None)
///   == Error(project_starts.NotKnown)
/// ```
pub fn moved(
  started: List(Started),
  source: String,
  id: String,
  outcome: Outcome,
  by: Option(String),
) -> Result(List(Started), Unmoved) {
  // What this relay was never given it can't report on.
  case list.find(started, fn(start) { start.id == id && out(start, source) }) {
    Error(Nil) -> Error(NotKnown)
    Ok(start) -> {
      let next = stage_of(outcome)

      // A report counts only forward, so repeats and late ones are harmless.
      case rank(next) > rank(start.stage) {
        False -> Error(NothingNew)
        True ->
          Ok(
            list.map(started, fn(each) {
              case each.id == id {
                True -> Started(..each, stage: next, by:)
                False -> each
              }
            }),
          )
      }
    }
  }
}

/// Whether the relay was given this one.
fn out(start: Started, source: String) -> Bool {
  start.source == source && rank(start.stage) >= rank(Sent)
}

/// The stage a report puts a start in. The router has not heard of a new end.
fn stage_of(outcome: Outcome) -> Stage {
  case outcome {
    IsPosted -> Posted
    IsAccepted -> Accepted
    HasEnded(ending:) -> Over(ending:, news: Untold)
  }
}

/// How far along a stage is. Nothing leaves the last, and a dropped one is never
/// given to a relay.
fn rank(stage: Stage) -> Int {
  case stage {
    Dropped -> -1
    Held(..) -> 0
    Sent -> 1
    Posted -> 2
    Accepted -> 3
    Over(..) -> 4
  }
}

/// Whether a message is the answer that a start waited for: its writer is the one
/// it was meant for. It then counts as said to the agent, whatever the relay's own
/// flag says.
///
/// ## Examples
///
/// ```gleam
/// assert !project_starts.is_the_answer([], "room", "p-1-1", "ada")
/// ```
pub fn is_the_answer(
  started: List(Started),
  source: String,
  id: String,
  sender: String,
) -> Bool {
  use start <- list.any(started)

  // A thread for the whole room waits for nobody in particular.
  let to = case start.kind {
    Thread(to:) -> to
    HandOff(to:) -> Some(to)
    Team(..) -> None
  }

  start.id == id && out(start, source) && to == Some(sender)
}

/// Whether a relay's message about a start is news to the list. It is not when the
/// relay was never given the start, or the message is already there.
///
/// ## Examples
///
/// ```gleam
/// assert !project_starts.is_new_answer([], "room", "p-1-1", "r~room~9")
/// ```
pub fn is_new_answer(
  started: List(Started),
  source: String,
  id: String,
  trigger: String,
) -> Bool {
  use start <- list.any(started)
  start.id == id && out(start, source) && !list.contains(start.heard, trigger)
}

/// The list with a message kept as one that came back about a start.
///
/// ## Examples
///
/// ```gleam
/// assert project_starts.heard([], "p-1-1", "r~room~9") == []
/// ```
pub fn heard(
  started: List(Started),
  id: String,
  trigger: String,
) -> List(Started) {
  use start <- list.map(started)
  use <- bool.guard(when: start.id != id, return: start)
  Started(..start, heard: list.take([trigger, ..start.heard], max_heard))
}

/// The start a message came back about.
///
/// ## Examples
///
/// ```gleam
/// assert project_starts.answered_by([], "r~room~9") == Error(Nil)
/// ```
pub fn answered_by(
  started: List(Started),
  trigger: String,
) -> Result(Started, Nil) {
  list.find(started, fn(start) { list.contains(start.heard, trigger) })
}

/// The starts that ended without the router having heard, oldest first.
///
/// ## Examples
///
/// ```gleam
/// assert project_starts.untold([]) == []
/// ```
pub fn untold(started: List(Started)) -> List(Started) {
  list.filter(started, fn(start) {
    case start.stage {
      Over(news: Untold, ..) -> True
      Over(news: Told, ..) | Held(..) | Dropped | Sent | Posted | Accepted ->
        False
    }
  })
  |> list.reverse
}

/// The list once the router was told how these ended.
///
/// ## Examples
///
/// ```gleam
/// assert project_starts.told([], ["p-1-1"]) == []
/// ```
pub fn told(started: List(Started), ids: List(String)) -> List(Started) {
  use start <- list.map(started)

  // Only an end is news.
  case start.stage, list.contains(ids, start.id) {
    Over(ending:, ..), True -> Started(..start, stage: Over(ending, Told))
    _, _ -> start
  }
}

// --- words --------------------------------------------------------------------

/// The wire word of a kind and whom it is for.
///
/// ## Examples
///
/// ```gleam
/// assert project_starts.kind_words(project_starts.HandOff("ada-bot"))
///   == #("handoff", option.Some("ada-bot"))
/// ```
pub fn kind_words(kind: Kind) -> #(String, Option(String)) {
  case kind {
    Thread(to:) -> #("thread", to)
    HandOff(to:) -> #("handoff", Some(to))
    Team(..) -> #("team", None)
  }
}

/// What a kind has beside its word and a name, written into the two forms a start is
/// kept and told in. Only a team has anything.
///
/// ## Examples
///
/// ```gleam
/// assert project_starts.plan_of(project_starts.HandOff("ada-bot")) == option.None
/// ```
pub fn plan_of(kind: Kind) -> Option(#(Int, List(Part))) {
  case kind {
    Team(hours:, parts:) -> Some(#(hours, parts))
    Thread(..) | HandOff(..) -> None
  }
}

/// A plan's own fields, for a record of the ledger or the snapshot. A start of another
/// kind has none, so what was written before there were teams reads as it did.
///
/// ## Examples
///
/// ```gleam
/// assert project_starts.plan_fields(project_starts.HandOff("ada-bot")) == []
/// ```
pub fn plan_fields(kind: Kind) -> List(#(String, wire.Json)) {
  case plan_of(kind) {
    None -> []
    Some(#(hours, parts)) -> [
      #("hours", wire.int(hours)),
      #(
        "members",
        wire.array(parts, fn(part) {
          wire.object([
            #("part", wire.string(part.part)),
            #("job", wire.string(part.job)),
            #("tokens", wire.int(part.tokens)),
          ])
        }),
      ),
    ]
  }
}

/// The kind that `kind_words` wrote, for the two that have nothing beside a name.
///
/// ## Examples
///
/// ```gleam
/// assert project_starts.kind_of("handoff", option.None) == Error(Nil)
/// ```
pub fn kind_of(word: String, to: Option(String)) -> Result(Kind, Nil) {
  case word, to {
    "thread", _ -> Ok(Thread(to:))
    "handoff", Some(to) -> Ok(HandOff(to:))
    _, _ -> Error(Nil)
  }
}

/// An outcome's word and, for a refusal, its reason's.
///
/// ## Examples
///
/// ```gleam
/// assert project_starts.outcome_words(project_starts.IsPosted)
///   == #("posted", option.None)
/// ```
pub fn outcome_words(outcome: Outcome) -> #(String, Option(String)) {
  case outcome {
    IsPosted -> #("posted", None)
    IsAccepted -> #("accepted", None)
    HasEnded(WasDone) -> #("done", None)
    HasEnded(WasClosed) -> #("closed", None)
    HasEnded(WasDeclined) -> #("declined", None)
    HasEnded(WasRefused(reason:)) -> #("refused", Some(reason_word(reason)))
  }
}

/// The wire word of a reason. `outcome_of` reads the same five.
fn reason_word(reason: Reason) -> String {
  case reason {
    AtItsLimit -> "limit"
    TooMuchWaits -> "waiting"
    IsPaused -> "paused"
    NobodyByThatName -> "unknown_name"
    NotLetThere -> "not_allowed"
  }
}

/// The outcome a relay's words stand for. The words are closed, so nothing a
/// room's members wrote can reach the router this way.
///
/// ## Examples
///
/// ```gleam
/// assert project_starts.outcome_of("refused", option.None) == Error(Nil)
/// ```
pub fn outcome_of(
  word: String,
  reason: Option(String),
) -> Result(Outcome, Nil) {
  case word, reason {
    "posted", None -> Ok(IsPosted)
    "accepted", None -> Ok(IsAccepted)
    "done", None -> Ok(HasEnded(WasDone))
    "closed", None -> Ok(HasEnded(WasClosed))
    "declined", None -> Ok(HasEnded(WasDeclined))
    "refused", Some("limit") -> Ok(HasEnded(WasRefused(AtItsLimit)))
    "refused", Some("waiting") -> Ok(HasEnded(WasRefused(TooMuchWaits)))
    "refused", Some("paused") -> Ok(HasEnded(WasRefused(IsPaused)))
    "refused", Some("unknown_name") ->
      Ok(HasEnded(WasRefused(NobodyByThatName)))
    "refused", Some("not_allowed") -> Ok(HasEnded(WasRefused(NotLetThere)))
    _, _ -> Error(Nil)
  }
}

/// Where a start stands, in a word for the router.
///
/// ## Examples
///
/// ```gleam
/// assert project_starts.stage_words(project_starts.Dropped)
///   == "dropped by the owner"
/// ```
pub fn stage_words(stage: Stage) -> String {
  case stage {
    Held(..) -> "waits for the owner"
    Dropped -> "dropped by the owner"
    Sent -> "on its way"
    Posted -> "posted"
    Accepted -> "accepted"
    Over(ending:, ..) -> ending_words(ending)
  }
}

/// How one ended, in words.
fn ending_words(ending: Ending) -> String {
  case ending {
    WasDone -> "done"
    WasClosed -> "closed"
    WasDeclined -> "declined"
    WasRefused(AtItsLimit) -> "not posted: the room's limit is reached"
    WasRefused(TooMuchWaits) ->
      "not posted: too much already waits for whoever it is meant for"
    WasRefused(IsPaused) -> "not posted: agents are paused there"
    WasRefused(NobodyByThatName) -> "not posted: nobody there has that name"
    WasRefused(NotLetThere) -> "not posted: the room does not let you"
  }
}

// --- compaction ---------------------------------------------------------------

/// What outlives a compaction: those written since `cutoff_ms`, at most `most`.
///
/// ## Examples
///
/// ```gleam
/// assert project_starts.kept([], 0, 10) == []
/// ```
pub fn kept(
  started: List(Started),
  cutoff_ms: Int,
  most: Int,
) -> List(Started) {
  list.filter(started, fn(start) { start.at_ms >= cutoff_ms })
  |> list.take(most)
}

/// Writes a start for the snapshot document.
///
/// ## Examples
///
/// ```gleam
/// // wire.array(outbox.started, project_starts.encode)
/// ```
pub fn encode(start: Started) -> wire.Json {
  let #(kind, to) = kind_words(start.kind)
  wire.object([
    #("id", wire.string(start.id)),
    #("source", wire.string(start.source)),
    #("kind", wire.string(kind)),
    #("to", wire.nullable(to, wire.string)),
    #("title", wire.string(start.title)),
    #("about", wire.nullable(start.about, wire.string)),
    #("at_ms", wire.int(start.at_ms)),
    #("stage", encode_stage(start.stage)),
    #("by", wire.nullable(start.by, wire.string)),
    #("heard", wire.array(start.heard, wire.string)),
    ..plan_fields(start.kind)
  ])
}

/// A stage as an object whose `is` names it.
fn encode_stage(stage: Stage) -> wire.Json {
  // Two stages carry more than their name.
  let #(name, fields) = case stage {
    Held(key:, text:) -> #("held", [
      #("key", wire.string(key)),
      #("text", wire.string(text)),
    ])
    Dropped -> #("dropped", [])
    Sent -> #("sent", [])
    Posted -> #("posted", [])
    Accepted -> #("accepted", [])
    Over(ending:, news:) -> {
      let #(word, reason) = outcome_words(HasEnded(ending))
      #("over", [
        #("outcome", wire.string(word)),
        #("reason", wire.nullable(reason, wire.string)),
        #("told", wire.bool(news == Told)),
      ])
    }
  }

  wire.object([#("is", wire.string(name)), ..fields])
}

/// Reads a start that `encode` wrote.
///
/// ## Examples
///
/// ```gleam
/// // decode.list(project_starts.decoder())
/// ```
pub fn decoder() -> decode.Decoder(Started) {
  use id <- decode.field("id", decode.string)
  use source <- decode.field("source", decode.string)
  use kind <- decode.then(kind_decoder("kind"))
  use title <- decode.field("title", decode.string)
  use about <- decode.field("about", decode.optional(decode.string))
  use at_ms <- decode.field("at_ms", decode.int)
  use stage <- decode.field("stage", stage_decoder())
  use by <- decode.field("by", decode.optional(decode.string))
  use heard <- decode.field("heard", decode.list(decode.string))
  decode.success(Started(
    id:,
    source:,
    kind:,
    title:,
    about:,
    at_ms:,
    stage:,
    by:,
    heard:,
  ))
}

/// Reads a kind from its word under `field` and the name under `to`.
///
/// ## Examples
///
/// ```gleam
/// // use kind <- decode.then(project_starts.kind_decoder("kind"))
/// ```
pub fn kind_decoder(field: String) -> decode.Decoder(Kind) {
  use word <- decode.field(field, decode.string)
  use to <- decode.field("to", decode.optional(decode.string))

  // A hand-off to nobody is not a value this module has.
  case word, kind_of(word, to) {
    "team", _ -> team_decoder()
    _, Ok(kind) -> decode.success(kind)
    _, Error(Nil) -> decode.failure(Thread(None), "a thread or a hand-off")
  }
}

/// Reads what `plan_fields` wrote.
fn team_decoder() -> decode.Decoder(Kind) {
  use hours <- decode.field("hours", decode.int)
  use parts <- decode.field(
    "members",
    decode.list({
      use part <- decode.field("part", decode.string)
      use job <- decode.field("job", decode.string)
      use tokens <- decode.field("tokens", decode.int)
      decode.success(Part(part:, job:, tokens:))
    }),
  )
  decode.success(Team(hours:, parts:))
}

/// Reads an outcome from its word and its reason.
///
/// ## Examples
///
/// ```gleam
/// // use outcome <- decode.then(project_starts.outcome_decoder())
/// ```
pub fn outcome_decoder() -> decode.Decoder(Outcome) {
  use word <- decode.field("outcome", decode.string)
  use reason <- decode.field("reason", decode.optional(decode.string))

  // The words are the relay's own, read a second time.
  case outcome_of(word, reason) {
    Ok(outcome) -> decode.success(outcome)
    Error(Nil) -> decode.failure(IsPosted, "an outcome")
  }
}

/// Reads a stage by its name.
fn stage_decoder() -> decode.Decoder(Stage) {
  use name <- decode.field("is", decode.string)

  // Only two stages carry anything.
  case name {
    "held" -> {
      use key <- decode.field("key", decode.string)
      use text <- decode.field("text", decode.string)
      decode.success(Held(key:, text:))
    }
    "over" -> {
      use outcome <- decode.then(outcome_decoder())
      use told <- decode.field("told", decode.bool)

      // The word tells an end from the other reports.
      let news = case told {
        True -> Told
        False -> Untold
      }

      // A stage that is no ending is not one that can be over.
      case outcome {
        HasEnded(ending:) -> decode.success(Over(ending:, news:))
        IsPosted | IsAccepted -> decode.failure(Dropped, "how a start ended")
      }
    }
    "dropped" -> decode.success(Dropped)
    "sent" -> decode.success(Sent)
    "posted" -> decode.success(Posted)
    "accepted" -> decode.success(Accepted)
    _ -> decode.failure(Dropped, "where a start stands")
  }
}
