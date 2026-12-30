//// A project's code routines: programs the owner approved, which the daemon runs
//// again and again with no model asking for them (protocol-change/161).
////
//// A reminder repeats a prompt, so each firing pays for a turn of the router's
//// model. A routine repeats a program. It costs a model nothing until it has
//// something to say, and then it wakes the router with that and nothing else.
////
//// This module is the value the ledger's lines fold into, and every rule about
//// it: what may be proposed, when a routine runs, what an ending does to it, and
//// what the router has still to hear. It does no I/O and reads no clock. The
//// project's actor (`client/daemon/project_host`) writes a line, folds it here
//// with the same function that a replay uses, and only then acts on it.
////
//// ## Why a program never changes
////
//// The owner approves a text they have read. A routine whose program could be
//// replaced would run something nobody approved, so a `Program` has no function
//// that changes one. Another program is another routine and waits for its own
//// approval.
////
//// ## Where one stands
////
//// `Waiting` until the owner approves it, `Active` from then on, and `Stopped`
//// after `max_failures` runs in a row have failed. An approval makes a stopped one
//// active again. Beside that, `last` says whether a run is going, and `news`
//// whether the router has still to hear something. A routine with either does not
//// start another run, so runs never overlap and no message is overwritten.
////
//// ## Flow
////
//// `drafted` → `proposed` → `approved` → `startable` → `started` → `ended` →
//// `untold` → `told`
////
//// 1. `drafted` checks what somebody asked for and gives the `Program`.
//// 2. `proposed` adds it, and `approved` lets it run, or `dropped` removes it.
//// 3. `startable` picks what runs now, `started` marks it, and `overdue` finds a
////    run that never answered.
//// 4. `ended` takes how a run went and decides what the router hears.
//// 5. `untold` gives that to the actor, and `told` clears it.

import client/host_glob
import core/json.{type JsonValue}
import gleam/bool
import gleam/dynamic/decode
import gleam/int
import gleam/json as wire
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import session_view/text_hygiene

/// The most routines a project has, whatever their standing.
pub const max_routines = 20

/// The most that wait for the owner at once. More would be a queue nobody reads.
pub const max_waiting = 5

/// The most routines of one project that run at the same time. Each run holds a
/// session of the daemon's while it goes.
pub const max_running = 2

/// The failures in a row that stop a routine.
pub const max_failures = 5

/// The most characters of a routine's name.
pub const max_name_chars = 80

/// The most bytes of a program. The owner is given it whole in one reply frame,
/// which holds 65,536 bytes, and escaping can double a program's length.
pub const max_source_bytes = 24_576

/// The most hosts one may reach.
pub const max_hosts = 20

/// The most characters of what a run says or of why it failed.
pub const max_said_chars = 4000

/// The shortest gap between two runs, in minutes.
pub const min_every_minutes = 15

/// The longest gap between two runs, in minutes: thirty days.
pub const max_every_minutes = 43_200

/// The longest a run may take, in minutes. It is the longest a `code_mode` call
/// may take.
pub const max_within_minutes = 15

/// How long a run may take when nobody says, in minutes.
pub const default_within_minutes = 5

/// How long past its limit a run may stay silent before it is given up, in
/// milliseconds. It covers opening the session and building the program, which the
/// program's own limit does not.
pub const grace_ms = 600_000

/// Whether a routine's program may start agents, which run on the owner's models.
pub type Agents {
  /// It may.
  MayStart

  /// It may not, so the program can cost no model run.
  StartsNone
}

/// What the owner approves. Nothing in it changes afterwards.
pub type Program {
  Program(
    /// What the routine is called.
    name: String,
    /// The program, as it is run.
    source: String,
    /// The time from the start of one run to the start of the next, in
    /// milliseconds.
    every_ms: Int,
    /// How long one run may take, in milliseconds.
    within_ms: Int,
    /// The hosts its jail may reach. With none it has no network.
    hosts: List(String),
    /// Whether it may start agents.
    agents: Agents,
  )
}

/// What somebody asks for, before it is checked.
pub type Draft {
  Draft(
    /// The name.
    name: String,
    /// The program.
    source: String,
    /// Minutes between runs.
    every_minutes: Int,
    /// Minutes one run may take, or none for the default.
    within_minutes: Option(Int),
    /// The hosts to reach.
    hosts: List(String),
    /// Whether it may start agents.
    agents: Agents,
  )
}

/// Whether a routine runs.
pub type Standing {
  /// It waits for the owner's approval.
  Waiting

  /// It runs when it is due.
  Active

  /// It failed too often in a row and waits for the owner.
  Stopped
}

/// How a run went.
pub type Outcome {
  /// It ended with nothing to say.
  Quiet

  /// It has something for the router.
  Said(
    /// The words.
    text: String,
  )

  /// The program is at fault: it was refused, did not build, failed or ran too
  /// long.
  Failed(
    /// What went wrong.
    why: String,
  )

  /// The run was cut short by something that is not the program's fault.
  Lost(
    /// What happened.
    why: String,
  )
}

/// The newest run of a routine.
pub type Last {
  /// It has not run.
  NeverRan

  /// A run is going.
  Going(
    /// When it began.
    since_ms: Int,
  )

  /// The run is over.
  Ended(
    /// When it ended.
    at_ms: Int,
    /// How it went.
    outcome: Outcome,
  )
}

/// What the router has still to hear about a routine.
pub type News {
  /// Nothing.
  NoNews

  /// The newest run's words, or that the routine stopped.
  Untold
}

/// One routine.
pub type Routine {
  Routine(
    /// Its id, which every command names it by.
    id: String,
    /// What it runs, and with what permissions.
    program: Program,
    /// Who asked for it, `owner` or `router`.
    by: String,
    /// When it was asked for.
    at_ms: Int,
    /// Whether it runs.
    standing: Standing,
    /// How many runs have begun. The newest run has this number.
    runs: Int,
    /// When the run before the newest began, which the newest is told.
    before_ms: Option(Int),
    /// When it is next due.
    due_ms: Int,
    /// How many runs have failed since the last that did not.
    failures: Int,
    /// The newest run.
    last: Last,
    /// What the router has still to hear.
    news: News,
  )
}

// --- asking for one -----------------------------------------------------------

/// The program a draft asks for, or why it can't be had. The words go to whoever
/// asked, so each names the bound that was crossed.
///
/// ## Examples
///
/// ```gleam
/// // project_routines.drafted([], "router", draft)
/// // -> Ok(program)
/// ```
pub fn drafted(
  routines: List(Routine),
  by: String,
  draft: Draft,
) -> Result(Program, String) {
  use Nil <- result.try(room_for(routines, by))
  use name <- result.try(checked_name(draft.name))
  use Nil <- result.try(checked_source(draft.source))
  use every <- result.try(within_bounds(
    draft.every_minutes,
    min_every_minutes,
    max_every_minutes,
    "`every_minutes`",
  ))
  use within <- result.try(within_bounds(
    option.unwrap(draft.within_minutes, default_within_minutes),
    1,
    max_within_minutes,
    "`within_minutes`",
  ))
  use hosts <- result.map(checked_hosts(draft.hosts))
  Program(
    name:,
    source: draft.source,
    every_ms: every * 60_000,
    within_ms: within * 60_000,
    hosts:,
    agents: draft.agents,
  )
}

/// Whether one more fits. Only the router's wait for the owner, so only those are
/// held to `max_waiting`.
fn room_for(routines: List(Routine), by: String) -> Result(Nil, String) {
  let waiting =
    list.count(routines, fn(routine) { routine.standing == Waiting })

  // The larger bound comes first, because declining a proposal clears both.
  case
    list.length(routines) < max_routines,
    by == "owner" || waiting < max_waiting
  {
    False, _ ->
      Error(
        "the project has "
        <> int.to_string(max_routines)
        <> " routines, which is the most; drop one first",
      )
    True, False ->
      Error(
        int.to_string(max_waiting)
        <> " routines already wait for the owner; wait until they answer one",
      )
    True, True -> Ok(Nil)
  }
}

/// The name in one line of a bounded length. It is shown in lists and to the
/// router, so nothing that looks like another line gets in.
fn checked_name(name: String) -> Result(String, String) {
  let trimmed = string.trim(name)
  let plain =
    string.to_utf_codepoints(trimmed)
    |> list.all(fn(point) {
      let code = string.utf_codepoint_to_int(point)
      code > 31 && code != 127
    })

  // One refusal covers the three, because one sentence says them all.
  case trimmed != "" && plain && string.length(trimmed) <= max_name_chars {
    True -> Ok(trimmed)
    False ->
      Error(
        "a routine's name is one line of 1 to "
        <> int.to_string(max_name_chars)
        <> " characters",
      )
  }
}

/// Refuses a program nobody could judge by reading it: an empty one, one too long
/// for the page, and one whose text is not all visible.
fn checked_source(source: String) -> Result(Nil, String) {
  let bytes = string.byte_size(source)

  // Every view of the program is cleaned of characters that hide or reorder text.
  // One that has them would not be shown as it runs, so it can't be approved.
  let as_shown = text_hygiene.unchanged_prefix(source) == bytes

  // The size comes before the characters, so that a long program is told the
  // thing that cannot be mended by retyping it.
  case string.trim(source) != "", bytes <= max_source_bytes, as_shown {
    False, _, _ -> Error("the program is empty")
    True, True, False ->
      Error(
        "the program holds a tab, a carriage return or an invisible character; "
        <> "use spaces and plain line ends",
      )
    True, False, _ ->
      Error(
        "a routine's program holds at most "
        <> int.to_string(max_source_bytes)
        <> " bytes",
      )
    True, True, True -> Ok(Nil)
  }
}

/// A number between two bounds, or words that name both.
fn within_bounds(
  value: Int,
  least: Int,
  most: Int,
  what: String,
) -> Result(Int, String) {
  case value >= least && value <= most {
    True -> Ok(value)
    False ->
      Error(
        what
        <> " is from "
        <> int.to_string(least)
        <> " to "
        <> int.to_string(most),
      )
  }
}

/// The hosts as the sandbox reads them. One it would refuse is refused here, or
/// every run would fail on it.
fn checked_hosts(hosts: List(String)) -> Result(List(String), String) {
  use <- bool.lazy_guard(when: list.length(hosts) > max_hosts, return: fn() {
    Error("a routine reaches at most " <> int.to_string(max_hosts) <> " hosts")
  })
  list.try_map(hosts, host_glob.normalize)
  |> result.map(list.unique)
}

// --- the list -----------------------------------------------------------------

/// The list with a new routine, which waits for approval.
///
/// ## Examples
///
/// ```gleam
/// // project_routines.proposed([], "c-7", program, "router", now)
/// ```
pub fn proposed(
  routines: List(Routine),
  id: String,
  program: Program,
  by: String,
  at_ms: Int,
) -> List(Routine) {
  list.append(routines, [
    Routine(
      id:,
      program:,
      by:,
      at_ms:,
      standing: Waiting,
      runs: 0,
      before_ms: None,
      due_ms: at_ms,
      failures: 0,
      last: NeverRan,
      news: NoNews,
    ),
  ])
}

/// The list after the owner approved one. It is due at once, so that they see it
/// work. A routine that is active already stays as it is, or approving twice
/// would run it out of turn.
///
/// ## Examples
///
/// ```gleam
/// assert project_routines.approved([], "c-7", 0) == []
/// ```
pub fn approved(
  routines: List(Routine),
  id: String,
  at_ms: Int,
) -> List(Routine) {
  use routine <- at(routines, id)

  // Only one that does not run has anything to gain from it.
  case routine.standing {
    Active -> routine
    Waiting | Stopped ->
      Routine(..routine, standing: Active, failures: 0, due_ms: at_ms)
  }
}

/// The list without one.
///
/// ## Examples
///
/// ```gleam
/// assert project_routines.dropped([], "c-7") == []
/// ```
pub fn dropped(routines: List(Routine), id: String) -> List(Routine) {
  list.filter(routines, fn(routine) { routine.id != id })
}

/// The routine of an id.
///
/// ## Examples
///
/// ```gleam
/// assert project_routines.find([], "c-7") == Error(Nil)
/// ```
pub fn find(routines: List(Routine), id: String) -> Result(Routine, Nil) {
  list.find(routines, fn(routine) { routine.id == id })
}

/// The list with a change to one routine.
fn at(
  routines: List(Routine),
  id: String,
  change: fn(Routine) -> Routine,
) -> List(Routine) {
  use routine <- list.map(routines)
  use <- bool.guard(when: routine.id != id, return: routine)
  change(routine)
}

// --- running ------------------------------------------------------------------

/// The routines that start now, the longest due first, no more than there are
/// places for. One that waits for the owner, has stopped, still runs or has said
/// something the router has not heard is not among them.
///
/// ## Examples
///
/// ```gleam
/// assert project_routines.startable([], 0) == []
/// ```
pub fn startable(routines: List(Routine), now: Int) -> List(Routine) {
  let places = max_running - list.count(routines, is_going)

  routines
  |> list.filter(fn(routine) {
    routine.standing == Active
    && routine.due_ms <= now
    && !is_going(routine)
    && routine.news == NoNews
  })
  |> list.sort(fn(a, b) { int.compare(a.due_ms, b.due_ms) })
  |> list.take(int.max(places, 0))
}

/// Whether a run of it is going.
///
/// ## Examples
///
/// ```gleam
/// // project_routines.is_going(routine)
/// ```
pub fn is_going(routine: Routine) -> Bool {
  case routine.last {
    Going(..) -> True
    NeverRan | Ended(..) -> False
  }
}

/// The list once a run began. The next is due one gap after this one's start, so a
/// daemon that slept runs it once and not once for every gap it missed.
///
/// ## Examples
///
/// ```gleam
/// assert project_routines.started([], "c-7", 0) == []
/// ```
pub fn started(
  routines: List(Routine),
  id: String,
  at_ms: Int,
) -> List(Routine) {
  use routine <- at(routines, id)

  // `due_ms` is one gap past the start of the run before, once there was one.
  let before = case routine.last {
    NeverRan -> None
    Going(since_ms:) -> Some(since_ms)
    Ended(..) -> routine.before_ms
  }

  Routine(
    ..routine,
    runs: routine.runs + 1,
    before_ms: before,
    due_ms: at_ms + routine.program.every_ms,
    last: Going(since_ms: at_ms),
  )
}

/// The list once a run ended. An end that is not the newest run's, or that comes
/// for a run that is already over, changes nothing: a session that came back after
/// a restart may still report a run the project has given up.
///
/// ## Examples
///
/// ```gleam
/// assert project_routines.ended([], "c-7", 1, 0, project_routines.Quiet) == []
/// ```
pub fn ended(
  routines: List(Routine),
  id: String,
  run: Int,
  at_ms: Int,
  outcome: Outcome,
) -> List(Routine) {
  use routine <- at(routines, id)

  // Only the newest run, while it is still going, can end.
  case routine.last {
    Going(since_ms:) if run == routine.runs -> {
      // A run that was cut short says nothing about the program, so it neither
      // counts towards stopping it nor clears what does.
      let failures = case outcome {
        Failed(..) -> routine.failures + 1
        Lost(..) -> routine.failures
        Quiet | Said(..) -> 0
      }

      let stops = failures >= max_failures && is_failure(outcome)
      Routine(
        ..routine,
        failures:,
        before_ms: Some(since_ms),
        standing: case stops {
          True -> Stopped
          False -> routine.standing
        },
        last: Ended(at_ms:, outcome:),
        news: case outcome, stops {
          Said(..), _ | _, True -> Untold
          Quiet, False | Failed(..), False | Lost(..), False -> NoNews
        },
      )
    }
    Going(..) | NeverRan | Ended(..) -> routine
  }
}

fn is_failure(outcome: Outcome) -> Bool {
  case outcome {
    Failed(..) -> True
    Quiet | Said(..) | Lost(..) -> False
  }
}

/// Whether a run is the one that goes now, which is the only one whose end counts.
///
/// ## Examples
///
/// ```gleam
/// assert !project_routines.awaits([], "c-7", 1)
/// ```
pub fn awaits(routines: List(Routine), id: String, run: Int) -> Bool {
  use routine <- list.any(routines)
  routine.id == id && routine.runs == run && is_going(routine)
}

/// The routines whose run has been silent past its limit and the grace, so that a
/// report that never comes can't hold a place for good.
///
/// ## Examples
///
/// ```gleam
/// assert project_routines.overdue([], 0) == []
/// ```
pub fn overdue(routines: List(Routine), now: Int) -> List(Routine) {
  use routine <- list.filter(routines)

  // Only a run that goes can be late.
  case routine.last {
    Going(since_ms:) -> now - since_ms > routine.program.within_ms + grace_ms
    NeverRan | Ended(..) -> False
  }
}

// --- the router ---------------------------------------------------------------

/// The first routine the router has still to hear about, if any.
///
/// ## Examples
///
/// ```gleam
/// assert project_routines.untold([]) == Error(Nil)
/// ```
pub fn untold(routines: List(Routine)) -> Result(Routine, Nil) {
  list.find(routines, fn(routine) { routine.news == Untold })
}

/// The list once the router was told about one.
///
/// ## Examples
///
/// ```gleam
/// assert project_routines.told([], "c-7") == []
/// ```
pub fn told(routines: List(Routine), id: String) -> List(Routine) {
  use routine <- at(routines, id)
  Routine(..routine, news: NoNews)
}

/// Words cut at `max_said_chars`, with a note that they were.
///
/// ## Examples
///
/// ```gleam
/// assert project_routines.bounded("two new issues") == "two new issues"
/// ```
pub fn bounded(text: String) -> String {
  // Counting stops at the bound, because a program may print a great deal.
  case string.drop_start(text, max_said_chars) {
    "" -> text
    _ -> string.slice(text, 0, max_said_chars) <> "\n[cut here]"
  }
}

// --- words --------------------------------------------------------------------

/// The wire word of a standing.
///
/// ## Examples
///
/// ```gleam
/// assert project_routines.standing_word(project_routines.Active) == "active"
/// ```
pub fn standing_word(standing: Standing) -> String {
  case standing {
    Waiting -> "waiting"
    Active -> "active"
    Stopped -> "stopped"
  }
}

/// The wire word of an outcome and the words that go with it, if any.
///
/// ## Examples
///
/// ```gleam
/// assert project_routines.outcome_words(project_routines.Quiet)
///   == #("quiet", option.None)
/// ```
pub fn outcome_words(outcome: Outcome) -> #(String, Option(String)) {
  case outcome {
    Quiet -> #("quiet", None)
    Said(text:) -> #("said", Some(text))
    Failed(why:) -> #("failed", Some(why))
    Lost(why:) -> #("lost", Some(why))
  }
}

/// The outcome that `outcome_words` wrote.
fn outcome_of(word: String, text: Option(String)) -> Result(Outcome, Nil) {
  case word, text {
    "quiet", _ -> Ok(Quiet)
    "said", Some(text) -> Ok(Said(text:))
    "failed", Some(why) -> Ok(Failed(why:))
    "lost", Some(why) -> Ok(Lost(why:))
    _, _ -> Error(Nil)
  }
}

// --- what the owner is shown --------------------------------------------------

/// How much of the newest run's words a row of a list has. The whole routine has
/// them all.
const row_chars = 300

/// A routine as a list shows it, without its program, which can be long.
///
/// ## Examples
///
/// ```gleam
/// // project_routines.row(routine)
/// ```
pub fn row(routine: Routine) -> JsonValue {
  json.Object(seen(routine, row_chars))
}

/// A routine with its program, which is what the owner reads to approve it.
///
/// ## Examples
///
/// ```gleam
/// // project_routines.whole(routine)
/// ```
pub fn whole(routine: Routine) -> JsonValue {
  json.Object(
    list.append(seen(routine, max_said_chars), [
      #("program", json.String(routine.program.source)),
    ]),
  )
}

/// What every view of a routine shows, with the last run's words cut to `chars`.
/// The program itself is not here: `whole` adds it for the one that is opened.
fn seen(routine: Routine, chars: Int) -> List(#(String, JsonValue)) {
  let program = routine.program

  // Nothing has a time to be due at until it has been approved.
  let due = case routine.standing {
    Active -> [#("due_ms", json.Int(routine.due_ms))]
    Waiting | Stopped -> []
  }

  list.flatten([
    [
      #("id", json.String(routine.id)),
      #("name", json.String(program.name)),
      #("by", json.String(routine.by)),
      #("at_ms", json.Int(routine.at_ms)),
      #("standing", json.String(standing_word(routine.standing))),
      #("every_minutes", json.Int(program.every_ms / 60_000)),
      #("within_minutes", json.Int(program.within_ms / 60_000)),
      #("hosts", json.Array(list.map(program.hosts, json.String))),
      #("agents", json.Bool(program.agents == MayStart)),
      #("runs", json.Int(routine.runs)),
    ],
    due,
    seen_last(routine.last, chars),
  ])
}

/// The newest run, which is left out before the first.
fn seen_last(last: Last, chars: Int) -> List(#(String, JsonValue)) {
  // A run that is going has no words yet, so it states only when it began.
  case last {
    NeverRan -> []
    Going(since_ms:) -> [
      #(
        "last",
        json.Object([
          #("outcome", json.String("running")),
          #("at_ms", json.Int(since_ms)),
        ]),
      ),
    ]
    Ended(at_ms:, outcome:) -> {
      let #(word, text) = outcome_words(outcome)
      let words =
        option.map(text, fn(text) {
          [#("text", json.String(string.slice(text, 0, chars)))]
        })
        |> option.unwrap([])
      [
        #(
          "last",
          json.Object([
            #("outcome", json.String(word)),
            #("at_ms", json.Int(at_ms)),
            ..words
          ]),
        ),
      ]
    }
  }
}

// --- the ledger's form --------------------------------------------------------

/// Writes a program for a ledger line.
///
/// ## Examples
///
/// ```gleam
/// // project_routines.encode_program(program)
/// ```
pub fn encode_program(program: Program) -> wire.Json {
  wire.object([
    #("name", wire.string(program.name)),
    #("source", wire.string(program.source)),
    #("every_ms", wire.int(program.every_ms)),
    #("within_ms", wire.int(program.within_ms)),
    #("hosts", wire.array(program.hosts, wire.string)),
    #("agents", wire.bool(program.agents == MayStart)),
  ])
}

/// Reads a program that `encode_program` wrote.
///
/// ## Examples
///
/// ```gleam
/// // decode.field("program", project_routines.program_decoder())
/// ```
pub fn program_decoder() -> decode.Decoder(Program) {
  use name <- decode.field("name", decode.string)
  use source <- decode.field("source", decode.string)
  use every_ms <- decode.field("every_ms", decode.int)
  use within_ms <- decode.field("within_ms", decode.int)
  use hosts <- decode.field("hosts", decode.list(decode.string))
  use agents <- decode.field("agents", decode.map(decode.bool, agents_of))
  decode.success(Program(name:, source:, every_ms:, within_ms:, hosts:, agents:))
}

/// What a stored or sent `agents` stands for.
///
/// ## Examples
///
/// ```gleam
/// assert project_routines.agents_of(True) == project_routines.MayStart
/// ```
pub fn agents_of(may: Bool) -> Agents {
  case may {
    True -> MayStart
    False -> StartsNone
  }
}

/// The fields of an outcome, which stand beside a record's own.
///
/// ## Examples
///
/// ```gleam
/// // project_routines.outcome_fields(project_routines.Quiet)
/// ```
pub fn outcome_fields(outcome: Outcome) -> List(#(String, wire.Json)) {
  let #(word, text) = outcome_words(outcome)
  [
    #("outcome", wire.string(word)),
    #("text", wire.nullable(text, wire.string)),
  ]
}

/// Reads the fields that `outcome_fields` wrote.
///
/// ## Examples
///
/// ```gleam
/// // use outcome <- decode.then(project_routines.outcome_decoder())
/// ```
pub fn outcome_decoder() -> decode.Decoder(Outcome) {
  use word <- decode.field("outcome", decode.string)
  use text <- decode.field("text", decode.optional(decode.string))

  // The words are closed, so a later build's outcome is refused, not guessed.
  case outcome_of(word, text) {
    Ok(outcome) -> decode.success(outcome)
    Error(Nil) -> decode.failure(Quiet, "a routine's outcome")
  }
}

/// Writes a routine for the ledger's snapshot.
///
/// ## Examples
///
/// ```gleam
/// // wire.array(host.routines, project_routines.encode)
/// ```
pub fn encode(routine: Routine) -> wire.Json {
  wire.object([
    #("id", wire.string(routine.id)),
    #("program", encode_program(routine.program)),
    #("by", wire.string(routine.by)),
    #("at_ms", wire.int(routine.at_ms)),
    #("standing", wire.string(standing_word(routine.standing))),
    #("runs", wire.int(routine.runs)),
    #("before_ms", wire.nullable(routine.before_ms, wire.int)),
    #("due_ms", wire.int(routine.due_ms)),
    #("failures", wire.int(routine.failures)),
    #("last", encode_last(routine.last)),
    #("untold", wire.bool(routine.news == Untold)),
  ])
}

/// The newest run as the ledger keeps it, tagged by `is` for `last_decoder`.
fn encode_last(last: Last) -> wire.Json {
  case last {
    NeverRan -> wire.object([#("is", wire.string("never"))])
    Going(since_ms:) ->
      wire.object([
        #("is", wire.string("going")),
        #("at_ms", wire.int(since_ms)),
      ])
    Ended(at_ms:, outcome:) ->
      wire.object([
        #("is", wire.string("ended")),
        #("at_ms", wire.int(at_ms)),
        ..outcome_fields(outcome)
      ])
  }
}

/// Reads a routine that `encode` wrote.
///
/// ## Examples
///
/// ```gleam
/// // decode.list(project_routines.decoder())
/// ```
pub fn decoder() -> decode.Decoder(Routine) {
  use id <- decode.field("id", decode.string)
  use program <- decode.field("program", program_decoder())
  use by <- decode.field("by", decode.string)
  use at_ms <- decode.field("at_ms", decode.int)
  use standing <- decode.field("standing", standing_decoder())
  use runs <- decode.field("runs", decode.int)
  use before_ms <- decode.field("before_ms", decode.optional(decode.int))
  use due_ms <- decode.field("due_ms", decode.int)
  use failures <- decode.field("failures", decode.int)
  use last <- decode.field("last", last_decoder())
  use news <- decode.field(
    "untold",
    decode.map(decode.bool, fn(untold) {
      case untold {
        True -> Untold
        False -> NoNews
      }
    }),
  )

  decode.success(Routine(
    id:,
    program:,
    by:,
    at_ms:,
    standing:,
    runs:,
    before_ms:,
    due_ms:,
    failures:,
    last:,
    news:,
  ))
}

/// Reads a standing. An unknown word fails rather than falling back to one, for a
/// guess here could run a program nobody approved.
fn standing_decoder() -> decode.Decoder(Standing) {
  use word <- decode.then(decode.string)

  // A word from a later build stops the read, which stops the start.
  case word {
    "waiting" -> decode.success(Waiting)
    "active" -> decode.success(Active)
    "stopped" -> decode.success(Stopped)
    _ -> decode.failure(Waiting, "a routine's standing")
  }
}

/// Reads what `encode_last` wrote. The tag decides which fields must be there.
fn last_decoder() -> decode.Decoder(Last) {
  use word <- decode.field("is", decode.string)

  // Each word has its own fields.
  case word {
    "never" -> decode.success(NeverRan)
    "going" -> {
      use since_ms <- decode.field("at_ms", decode.int)
      decode.success(Going(since_ms:))
    }
    "ended" -> {
      use at_ms <- decode.field("at_ms", decode.int)
      use outcome <- decode.then(outcome_decoder())
      decode.success(Ended(at_ms:, outcome:))
    }
    _ -> decode.failure(NeverRan, "a routine's last run")
  }
}
