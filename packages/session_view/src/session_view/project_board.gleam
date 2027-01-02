//// The project board: the daemon's `projects.board` and `projects.ticket`
//// replies, decoded totally, and the words both hosts use for them
//// (protocol-change/106).
////
//// A project is a set of tickets. Most of them need nobody, and the board
//// exists for the few that need a person: a question a worker asked, a branch
//// waiting for review, an input that never reached its worker, a worker that
//// reported itself blocked or failed. This module orders tickets so those come
//// first, groups them by the stage word the daemon sent, and says why each
//// ticket was allowed to exist in plain sentences. The terminal's board
//// screen and the web view's Projects section both draw from it, so the order
//// and the words cannot differ between them.
////
//// Three rules from the protocol govern the decoders.
////
//// - A stage is the daemon's spelling and is never derived here. A stage this
////   client does not know, as a newer daemon may send, is kept as text and
////   drawn as text. It counts as needing a person when it is spelled
////   `person/...`, because that prefix is the protocol's own marker.
//// - An absent field is unknown and is never zero. A ticket with no
////   `opened_ms` has no age, and the words say so; a ticket with no title is
////   drawn as untitled rather than with an empty line.
//// - Every string is external text. A title or a question can come from a
////   message anyone could write. The decoders pass each one through
////   `text_hygiene` once, so a terminal escape sequence or a control character
////   cannot reach a screen, and a host draws the result as text. Markup needs
////   no special handling here, because neither host interprets text as markup.
////
//// A row the decoders cannot address, one with no usable `id`, is counted in
//// `Board.unreadable` and left out. Dropping it silently would hide a ticket,
//// and keeping it would offer a command that names nothing.
////
//// ## Flow
////
//// `decode_board` → `ordered` → `groups` → `health_words`
////
//// 1. `decode_board` reads the board reply into a `Board`, and
////    `decode_detail` reads the ticket reply into a `Detail`.
//// 2. `ordered` puts needs-a-person tickets first, by stage urgency, newest
////    first within a stage.
//// 3. `groups` splits the ordered tickets into runs of one stage word, which
////    is what a host draws as headings.
//// 4. `health_words` is the one line a healthy board shows, and
////    `mandate_words` and `age_words` are the sentences a row and a detail
////    page add. `overlap_words` says how two tickets meet.

import core/json.{type JsonValue}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import session_view/project_held.{type Held}
import session_view/project_notebook.{type Note, type Proposal, type Reminder}
import session_view/project_reactions
import session_view/project_routine.{type Routine}
import session_view/text_hygiene

/// How long a host that shows the board waits before reading it again, in
/// milliseconds. The daemon pushes nothing about projects, so a poll and the
/// board's `revision` are how an open screen learns of a change.
pub const refresh_ms = 5000

/// The most characters of an id this client accepts. The daemon's own ids are
/// far shorter, and the bound keeps a hostile one out of a URL or a command.
const id_limit = 128

/// A ticket's stage, in the daemon's own spelling.
pub type Stage {
  /// An input never reached the worker. `person/delivery`.
  PersonDelivery

  /// The worker asked a question. `person/answer`.
  PersonAnswer

  /// The work waits for a person's review. `person/review`.
  PersonReview

  /// The worker reported itself blocked. `person/blocked`.
  PersonBlocked

  /// The worker reported failure. `person/failed`.
  PersonFailed

  /// The check failed at the ticket's latest commit and nobody is handling it.
  /// `person/check`.
  PersonCheck

  /// Waiting for a session. `queued`.
  Queued

  /// Nothing is running and nothing is wanted. `idle`.
  Idle

  /// A worker is on it. `working`.
  Working

  /// The ticket ended. `ended/<outcome>`.
  Ended(
    /// The outcome word after `ended/`, such as `merged`.
    outcome: String,
  )

  /// A stage this client does not know, kept as the daemon sent it.
  UnknownStage(
    /// The stage word, made safe to draw.
    word: String,
  )
}

/// Something the daemon says a person can do with a ticket now. The daemon
/// lists these from the engine's own rules, so a client shows a control for
/// each one listed and derives none of them from the stage.
pub type Action {
  /// Answer the worker's open question.
  CanAnswer

  /// Accept the work and close the ticket.
  CanClose

  /// Ask for a new worker.
  CanRetry

  /// Run the check again on the commit it already judged.
  CanRecheck

  /// Publish the ticket's head.
  CanPublish

  /// Put the latest commit on a branch of the owner's own repository.
  CanLand

  /// Withdraw the ticket's mandate.
  CanStop

  /// An action this client does not know, kept as the daemon sent it. No
  /// control is drawn for it.
  UnknownAction(
    /// The action word, made safe to draw.
    word: String,
  )
}

/// What the daemon's check made of a ticket's latest commit.
pub type CheckOutcome {
  /// The check passed. `passed`.
  CheckPassed

  /// The check failed. `failed`.
  CheckFailed

  /// A person published past the check. `overridden`.
  CheckOverridden

  /// The check ran and gave no result. `unfinished`.
  CheckUnfinished

  /// The check has not run, because the project's template cannot vouch for
  /// the environment yet. `waiting`.
  CheckWaiting

  /// An outcome this client does not know, kept as the daemon sent it.
  CheckUnknown(
    /// The word, made safe to draw.
    word: String,
  )
}

/// The result of the daemon's check for one commit. Everything in it is the
/// daemon's or the check's: `output` is what a process printed while running
/// the worker's code, and is drawn as text and never as markup.
pub type Check {
  Check(
    /// The commit the check is about.
    commit: String,
    /// What it made of the commit.
    outcome: CheckOutcome,
    /// When it ran, in Unix milliseconds. None is unknown.
    at_ms: Option(Int),
    /// The command that ran, when the daemon recorded it.
    command: Option(String),
    /// The bounded tail of what it printed, led by its exit status, when the
    /// daemon recorded it. Several lines.
    output: Option(String),
    /// `test` or `environment` for a failure, when the daemon said.
    cause: Option(String),
    /// `worker` when the worker was sent back to a failure, `person` when
    /// nobody was, when the daemon said.
    handling: Option(String),
    /// The daemon's own sentence, such as why a check is waiting.
    note: Option(String),
  )
}

/// Why a ticket was allowed to exist, as the daemon recorded it.
pub type Mandate {
  Mandate(
    /// `explicit` or `inferred`, or the daemon's word for a strength this
    /// client does not know.
    strength: String,
    /// How the mandate arose: `composer`, `addressed`, `follow_up`,
    /// `overheard`, `automation`, `rule`, or a word this client does not know.
    via: String,
    /// The source of the message, such as `composer` or `github`.
    source: String,
    /// The actor who wrote it.
    actor: String,
    /// The policy version it was judged under.
    policy_version: String,
  )
}

/// A worker's question for a person. The answer echoes `seq`.
pub type Question {
  Question(
    /// The question's sequence number. An answer to any other is refused.
    seq: Int,
    /// What the worker asked, as text.
    text: String,
    /// The options the worker offered, possibly none.
    options: List(String),
  )
}

/// One ticket as the board and the detail both carry it.
pub type Ticket {
  Ticket(
    /// The ticket's id, which commands name.
    id: String,
    /// The capped title, or none when the daemon sent none.
    title: Option(String),
    /// The daemon's stage.
    stage: Stage,
    /// The worker's session id, once one is bound.
    session: Option(String),
    /// The machine its worker runs on, as the daemon writes it, or none for the
    /// daemon's own machine and from a daemon that predates the field.
    runs_on: Option(String),
    /// Why it was allowed, or none when the daemon did not say.
    mandate: Option(Mandate),
    /// When the opening message arrived, in Unix milliseconds. None is
    /// unknown, which is not the same as zero.
    opened_ms: Option(Int),
    /// The open question, if any.
    question: Option(Question),
    /// The pull request address, once there is one.
    pull_request: Option(String),
    /// The branch of the owner's own repository its work was last put on, once
    /// it was.
    landed: Option(Landed),
    /// Why the daemon ended the worker's attempt as failed, when the worker
    /// never reported, in the daemon's words.
    failure: Option(String),
    /// What a person can do with the ticket now, as the daemon listed it. A
    /// daemon that sends none offers none.
    actions: List(Action),
    /// What the check made of the latest commit, once it made anything.
    check: Option(Check),
  )
}

/// Where a ticket's work was put in the owner's own repository
/// (protocol-change/143).
pub type Landed {
  Landed(
    /// The branch.
    branch: String,
    /// The commit it was put at, in full, or empty when the daemon gave none.
    commit: String,
  )
}

/// A page of the board.
pub type Board {
  Board(
    /// The project's id.
    project: String,
    /// The ledger's newest sequence number. A new board with the same
    /// revision as the last one changes nothing a person can see.
    revision: Int,
    /// All tickets in the project, which may exceed the page.
    total: Int,
    /// The tickets on this page, in the order they arrived.
    tickets: List(Ticket),
    /// Rows this client could not address and left out.
    unreadable: Int,
    /// What `observe` rules recorded as work they would have done, newest
    /// first. The owner reads these to judge a rule before it acts.
    would: List(Would),
    /// The configured rules with their modes and where each stands on its
    /// verdict, in the order the owner wrote them.
    rules: List(Rule),
    /// What the router decided about the triggers it was given, newest first,
    /// or none from a daemon that predates the read.
    decisions: List(Decision),
    /// Whether the router has a batch out, or none from a daemon that predates
    /// the read.
    router: Option(Router),
    /// What the daemon has asked of Jev since it started, or none from a daemon
    /// that predates the count, one whose client is not metered, or a board page
    /// after the first.
    jev: Option(JevUse),
    /// What each source said about itself, such as why it is not being read or
    /// when a rate limit ends, in the order sent. A source with nothing to say
    /// adds none, so an empty list means every source is reading normally.
    notes: List(String),
    /// The open tickets that change the same files. It is empty from a daemon
    /// that predates the read. The daemon compares beside its ledger, so this
    /// can change while `revision` does not.
    overlaps: Overlaps,
    /// The router's replies to people outside the project that wait for the
    /// owner, oldest first. Like the comparison above it can change while
    /// `revision` does not, because a ruling writes no ledger line.
    held: List(Held),
    /// The settings the router proposed, which wait for the owner, oldest first.
    proposals: List(Proposal),
    /// What the router keeps in mind, oldest first.
    remembered: List(Note),
    /// What the router is woken for, oldest first. Only a host that has the
    /// project beside it puts these on a board; elsewhere `projects.reminders`
    /// gives them.
    reminders: List(Reminder),
    /// The programs it runs on a schedule, oldest first, from the same host, and
    /// without their text.
    routines: List(Routine),
  )
}

/// Which open tickets change the same files, as the daemon last compared them.
pub type Overlaps {
  Overlaps(
    /// The pairs the daemon listed, those that conflict first.
    pairs: List(Overlap),
    /// All the pairs it found, which may exceed the ones listed.
    total: Int,
    /// How many tickets it could not compare, so that nothing said about them
    /// is not read as nothing found.
    unread: Int,
  )
}

/// Two tickets that change some of the same files.
pub type Overlap {
  Overlap(
    /// The newer ticket.
    left: Party,
    /// The older ticket.
    right: Party,
    /// Some of the files both change, as the daemon cut them.
    files: List(String),
    /// How many files both change.
    file_count: Int,
    /// Whether the two merge.
    merge: Merge,
  )
}

/// One ticket of an overlapping pair.
pub type Party {
  Party(
    /// The ticket's id, which commands name.
    id: String,
    /// Its title, or none when the daemon sent none.
    title: Option(String),
  )
}

/// Whether two tickets' commits merge.
pub type Merge {
  /// Git merged them with nothing to resolve.
  MergesCleanly

  /// Git left conflicts.
  Conflicts

  /// The daemon did not say, or said a word this client does not know.
  MergeUnknown
}

/// What was decided about one trigger, and by whom. It carries references and
/// fixed words and none of the trigger's text.
pub type Decision {
  Decision(
    /// The trigger's id.
    trigger: String,
    /// The ticket the decision opened, joined or resumed, when the daemon names
    /// one. A decision that opened none, and a daemon that predates the field,
    /// have none.
    ticket: Option(String),
    /// The daemon's word: `accepted`, `attached`, `resumed`, `ignored`,
    /// `would_accept`, or a word this client does not know, kept as text.
    decision: String,
    /// When the trigger arrived, in Unix milliseconds, when known.
    at_ms: Option(Int),
    /// Who decided it: `jev`, `model` (the router's model) or a word this
    /// client does not know, kept as text.
    decider: String,
    /// The model Jev reported, for a Jev decision.
    model: Option(String),
    /// The basis points (hundredths of a percent) the decision rested on, for a
    /// Jev decision that has them.
    probability: Option(Int),
    /// The likeliest reason, for a Jev decline.
    reason: Option(String),
    /// Why Jev left the trigger to the router, for a router decision after Jev.
    fallback: Option(String),
    /// Which service answered, for a Jev decision: `hosted`, or `local` for one
    /// on the daemon's machine. A daemon that predates the field sends none.
    service: Option(String),
  )
}

/// What the daemon has asked of Jev since it started. Every field is a count
/// the daemon kept, and an absent or malformed one is zero.
pub type JevUse {
  JevUse(
    /// Requests sent to the service.
    requests: Int,
    /// Of those, the ones that got a valid answer.
    answered: Int,
    /// Of those, the ones that failed to get a usable reply.
    unreachable: Int,
    /// Of those, the ones whose reply was refused as invalid.
    malformed: Int,
    /// Milliseconds spent in all the requests sent.
    elapsed_ms: Int,
    /// Input tokens billed.
    input_tokens: Int,
    /// Triggers left to the model router, by the daemon's reason word, in the
    /// order sent.
    fallbacks: List(#(String, Int)),
  )
}

/// The router's state as the board reports it.
pub type Router {
  Router(
    /// Whether a batch is out with the router: `idle`, `busy`, or a word this
    /// client does not know.
    phase: String,
    /// How many candidates wait to be offered.
    queued: Int,
    /// How many the router holds now.
    offered: Int,
    /// The question it waits for the owner to answer, on one line.
    asking: Option(String),
  )
}

/// One configured rule: its mode and where its verdict stands. A rule may
/// run on its own only with a current passing verdict.
pub type Rule {
  Rule(
    /// The rule's name.
    name: String,
    /// `off`, `observe`, `auto`, or a word this client does not know.
    mode: String,
    /// `none`, `failing`, `stale`, `current`, or a word this client does not
    /// know.
    verdict: String,
    /// The daemon's sentence about the verdict, which says what a pass
    /// claims.
    words: String,
    /// The triggers a person has labelled for the rule.
    labelled: Int,
    /// The labels a verdict needs.
    needed: Int,
    /// The live verdict run for this rule, when the daemon holds one. It is
    /// none before the first run and after a daemon restart, and also when
    /// the daemon predates the field.
    run: Option(Run),
  )
}

/// A live verdict run as the daemon reports it: in flight with its progress,
/// or ended with its outcome. The daemon keeps it in memory only.
pub type Run {
  /// The run is going.
  RunGoing(
    /// The trials finished so far.
    done: Int,
    /// The trials the run will make in all.
    of: Int,
    /// The model calls made so far.
    calls: Int,
    /// The tokens spent so far.
    tokens: Int,
  )

  /// The run is over.
  RunOver(
    /// `passed`, `failed`, `incomplete`, or a word this client does not know.
    state: String,
    /// The daemon's sentence about the outcome.
    words: String,
    /// The model calls the run made.
    calls: Int,
    /// The tokens the run spent.
    tokens: Int,
  )
}

/// The mode a rule is set to. The client offers all four and leaves it to
/// the daemon to refuse `auto` without a current passing verdict.
pub type RuleMode {
  /// The rule matches nothing.
  ModeOff

  /// The rule records what it would have done and does nothing.
  ModeObserve

  /// The rule acts on its own.
  ModeAuto

  /// The rule acts on its own a few times a day, and needs no verdict.
  ModeLimited
}

/// The word `projects.set_mode` takes for a mode.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.mode_word(project_board.ModeAuto) == "auto"
/// ```
pub fn mode_word(mode: RuleMode) -> String {
  case mode {
    ModeOff -> "off"
    ModeObserve -> "observe"
    ModeAuto -> "auto"
    ModeLimited -> "limited"
  }
}

/// Reads a mode word typed on a command line. Only the four words the
/// protocol takes are modes; anything else is none and is refused before a
/// request is made.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.parse_mode("observe") == Ok(project_board.ModeObserve)
/// assert project_board.parse_mode("on") == Error(Nil)
/// ```
pub fn parse_mode(word: String) -> Result(RuleMode, Nil) {
  case word {
    "off" -> Ok(ModeOff)
    "observe" -> Ok(ModeObserve)
    "auto" -> Ok(ModeAuto)
    "limited" -> Ok(ModeLimited)
    _ -> Error(Nil)
  }
}

/// Which lane `projects.verdict` measures a rule in.
pub type Lane {
  /// The current gate over the recorded triggers. It costs nothing and does
  /// not unlock `auto`.
  Replay

  /// The router's own model, three trials per labelled trigger. It spends
  /// model calls and is the only lane that unlocks `auto`.
  Live
}

/// The word `projects.verdict` takes for a lane.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.lane_word(project_board.Live) == "live"
/// ```
pub fn lane_word(lane: Lane) -> String {
  case lane {
    Replay -> "replay"
    Live -> "live"
  }
}

/// The trials a live run makes for each labelled trigger, as the protocol
/// documents. It is used only to tell the owner what a live run will cost
/// before it is confirmed.
pub const live_trials_per_trigger = 3

/// The first line of the confirmation of a live verdict: what the run is and
/// that it spends model calls.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.live_warning_words("ci")
///   == "A live verdict on ci spends real model calls."
/// ```
pub fn live_warning_words(rule: String) -> String {
  "A live verdict on " <> rule <> " spends real model calls."
}

/// The second line of the confirmation: the labelled count and the number of
/// model calls the run will make.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.live_count_words(30)
///   == "30 labelled triggers, 3 trials each: about 90 calls."
/// ```
pub fn live_count_words(labelled: Int) -> String {
  int.to_string(labelled)
  <> " labelled triggers, "
  <> int.to_string(live_trials_per_trigger)
  <> " trials each: about "
  <> int.to_string(labelled * live_trials_per_trigger)
  <> " calls."
}

/// A run in words: progress while it goes, then the outcome in the daemon's
/// own sentence.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.run_words(project_board.RunGoing(12, 90, 12, 5100))
///   == "live run: 12 of 90 trials, 12 calls, 5100 tokens"
/// ```
pub fn run_words(run: Run) -> String {
  case run {
    RunGoing(done:, of:, calls:, tokens:) ->
      "live run: "
      <> int.to_string(done)
      <> " of "
      <> int.to_string(of)
      <> " trials, "
      <> int.to_string(calls)
      <> " calls, "
      <> int.to_string(tokens)
      <> " tokens"
    RunOver(state:, words:, calls:, tokens:) ->
      "live run "
      <> state
      <> ", "
      <> int.to_string(calls)
      <> " calls, "
      <> int.to_string(tokens)
      <> " tokens: "
      <> words
  }
}

/// What the owner decided about a recorded trigger.
pub type Judgement {
  /// The project should have taken it on as work.
  ShouldTake

  /// The project should not have.
  ShouldNotTake
}

/// The word `projects.label` takes for a judgement.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.judgement_word(project_board.ShouldTake) == "accept"
/// ```
pub fn judgement_word(judgement: Judgement) -> String {
  case judgement {
    ShouldTake -> "accept"
    ShouldNotTake -> "reject"
  }
}

/// A recorded trigger waiting for a person's label.
pub type Candidate {
  Candidate(
    /// The trigger's id.
    trigger: String,
    /// Who wrote it.
    actor: String,
    /// The start of its text, on one line.
    text: String,
    /// What the project did with it: `took`, `declined`, `not_asked`, or a
    /// word this client does not know.
    recorded: String,
  )
}

/// The triggers of one rule that want a label.
pub type Labels {
  Labels(
    /// The rule.
    rule: String,
    /// The triggers already labelled.
    labelled: Int,
    /// The labels a verdict needs.
    needed: Int,
    /// The triggers to label, newest first.
    candidates: List(Candidate),
  )
}

/// One inferred message that a rule in `observe` mode recorded as accepted
/// work and did nothing about.
pub type Would {
  Would(
    /// The message's id.
    trigger: String,
    /// The rule that matched it.
    rule: String,
    /// Who wrote it.
    actor: String,
    /// The start of its text, on one line.
    text: String,
    /// Where it can be read, as the daemon built the address from the
    /// project's remote. It is drawn as text and never made into a link by a
    /// client, like a pull request's address.
    link: Option(String),
  )
}

/// The most characters of a message a "would have done" row shows.
pub const would_text_limit = 160

/// Where an input stands with the worker.
pub type Delivery {
  /// The worker received it.
  Delivered

  /// It is queued until a session exists.
  Waiting

  /// It never reached the worker.
  Failed

  /// The gate did not admit it, so it was recorded and never delivered.
  Recorded

  /// A state this client does not know, as the daemon named it.
  UnknownDelivery(
    /// The word, made safe to draw.
    word: String,
  )
}

/// One message on a ticket's thread.
pub type Input {
  Input(
    /// The message's id.
    trigger: String,
    /// Where it stands with the worker.
    delivery: Delivery,
    /// Its source, when the ledger holds one.
    source: Option(String),
    /// Its actor, when the ledger holds one.
    actor: Option(String),
    /// Its text, when the ledger holds it. None is unknown, not empty.
    text: Option(String),
    /// The conversation line it arrived at, which a reaction on it names, when
    /// the daemon holds it.
    line: Option(Int),
    /// The emoji on it.
    marks: List(project_reactions.Mark),
  )
}

/// One worker session bound to a ticket over time.
pub type Assignment {
  Assignment(
    /// One-based sequence number within the ticket.
    seq: Int,
    /// The session id, none until the host binds one.
    session: Option(String),
    /// `pending`, `running`, `done/exited`, `done/crashed`, or a word this
    /// client does not know.
    status: String,
  )
}

/// A ticket's detail after the daemon accepted the owner's press on the input
/// that arrived at `line`.
///
/// ## Examples
///
/// ```gleam
/// // project_board.reacted(detail, 41, "👍", project_reactions.Add)
/// ```
pub fn reacted(
  detail: Detail,
  line: Int,
  emoji: String,
  change: project_reactions.Change,
) -> Detail {
  let inputs =
    list.map(detail.inputs, fn(each) {
      case each.line == Some(line) {
        True ->
          Input(
            ..each,
            marks: project_reactions.applied(each.marks, emoji, change),
          )
        False -> each
      }
    })

  Detail(..detail, inputs:)
}

/// A ticket with its assignments and inputs.
pub type Detail {
  Detail(
    /// The project's id.
    project: String,
    /// The ledger's newest sequence number when it was read.
    revision: Int,
    /// The ticket.
    ticket: Ticket,
    /// Its assignments, newest first.
    assignments: List(Assignment),
    /// Its inputs, oldest first.
    inputs: List(Input),
  )
}

/// A group of tickets that share a stage word.
pub type Group {
  Group(
    /// The word to draw as the heading.
    word: String,
    /// Whether the stage is one that needs a person.
    needs: Attention,
    /// The tickets, in board order.
    tickets: List(Ticket),
  )
}

/// Whether a stage needs a person.
pub type Attention {
  /// A person has to act.
  NeedsPerson

  /// Nobody has to act.
  NeedsNobody
}

/// The stage a wire word names. A word this client does not know is kept.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.parse_stage("person/answer") == project_board.PersonAnswer
/// assert project_board.parse_stage("ended/merged")
///   == project_board.Ended("merged")
/// ```
pub fn parse_stage(word: String) -> Stage {
  case word {
    "person/delivery" -> PersonDelivery
    "person/answer" -> PersonAnswer
    "person/review" -> PersonReview
    "person/blocked" -> PersonBlocked
    "person/failed" -> PersonFailed
    "person/check" -> PersonCheck
    "queued" -> Queued
    "idle" -> Idle
    "working" -> Working
    _ ->
      case string.split_once(word, "ended/") {
        Ok(#("", outcome)) -> Ended(text_hygiene.single_line(outcome))
        Ok(_) | Error(Nil) -> UnknownStage(text_hygiene.single_line(word))
      }
  }
}

/// The short word a row shows for a stage.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.stage_word(project_board.PersonAnswer) == "answer"
/// assert project_board.stage_word(project_board.Ended("merged")) == "ended: merged"
/// ```
pub fn stage_word(stage: Stage) -> String {
  case stage {
    PersonDelivery -> "delivery"
    PersonAnswer -> "answer"
    PersonReview -> "review"
    PersonBlocked -> "blocked"
    PersonFailed -> "failed"
    PersonCheck -> "check failed"
    Queued -> "queued"
    Idle -> "idle"
    Working -> "working"
    Ended(outcome) -> "ended: " <> outcome
    UnknownStage(word) ->
      case word {
        "" -> "unknown"
        _ -> word
      }
  }
}

/// Whether a stage needs a person. A stage this client does not know needs a
/// person when the daemon spelled it `person/...`.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.attention(project_board.PersonReview)
///   == project_board.NeedsPerson
/// assert project_board.attention(project_board.UnknownStage("person/triage"))
///   == project_board.NeedsPerson
/// assert project_board.attention(project_board.Working)
///   == project_board.NeedsNobody
/// ```
pub fn attention(stage: Stage) -> Attention {
  case stage {
    PersonDelivery
    | PersonAnswer
    | PersonReview
    | PersonBlocked
    | PersonFailed
    | PersonCheck -> NeedsPerson
    Queued | Idle | Working | Ended(_) -> NeedsNobody
    UnknownStage(word) ->
      case string.starts_with(word, "person/") {
        True -> NeedsPerson
        False -> NeedsNobody
      }
  }
}

/// Decodes a `projects.board` body. A body that is not an object with a
/// `project` and a `revision` is an error; a row inside it that cannot be
/// addressed is counted in `unreadable` and left out.
///
/// ## Examples
///
/// ```gleam
/// let body = json.Object([
///   #("project", json.String("p1")),
///   #("revision", json.Int(3)),
///   #("total", json.Int(0)),
///   #("tickets", json.Array([])),
/// ])
/// assert project_board.decode_board(body) |> result.is_ok
/// ```
pub fn decode_board(value: JsonValue) -> Result(Board, String) {
  case value {
    json.Object(fields) -> board_of(fields)
    _ -> Error("the board was not an object")
  }
}

/// Decodes a `projects.ticket` body.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.decode_detail(json.Null) |> result.is_error
/// ```
pub fn decode_detail(value: JsonValue) -> Result(Detail, String) {
  case value {
    json.Object(fields) -> detail_of(fields)
    _ -> Error("the ticket was not an object")
  }
}

/// The id of the project whose workspace is `workspace`, from a
/// `projects.list` body, or nothing when there is none.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.project_for(json.Null, "/work") == None
/// ```
pub fn project_for(listed: JsonValue, workspace: String) -> Option(String) {
  case listed {
    json.Object(fields) ->
      case list.key_find(fields, "projects") {
        Ok(json.Array(rows)) ->
          list.find_map(rows, fn(row) { project_row(row, workspace) })
          |> option.from_result
        Ok(_) | Error(Nil) -> None
      }
    _ -> None
  }
}

/// The workspace of every project in a `projects.list` body. A body that is
/// not a list, or a row that names no workspace, is an error rather than an
/// empty answer, because a caller asks this to learn that there is no project.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.workspaces(json.Null) == Error(Nil)
/// ```
pub fn workspaces(listed: JsonValue) -> Result(List(String), Nil) {
  case listed {
    json.Object(fields) ->
      case list.key_find(fields, "projects") {
        Ok(json.Array(rows)) -> list.try_map(rows, row_workspace)
        Ok(_) | Error(Nil) -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// The tickets in the order a person reads them: needs-a-person stages first,
/// most urgent first, then the rest. Within a stage the newest ticket comes
/// first, and a ticket with no known age comes after those that have one.
///
/// ## Examples
///
/// ```gleam
/// // project_board.ordered(board.tickets)
/// ```
pub fn ordered(tickets: List(Ticket)) -> List(Ticket) {
  list.sort(tickets, fn(a, b) {
    case int.compare(rank(a.stage), rank(b.stage)) {
      order.Eq -> newest_first(a, b)
      other -> other
    }
  })
}

/// Splits ordered tickets into runs that share a stage word, which is what a
/// host draws as headings. A group needs a person when its stage does.
///
/// ## Examples
///
/// ```gleam
/// // project_board.groups(project_board.ordered(board.tickets))
/// ```
pub fn groups(tickets: List(Ticket)) -> List(Group) {
  list.chunk(tickets, fn(ticket) { stage_word(ticket.stage) })
  |> list.filter_map(fn(run) {
    case run {
      [first, ..] ->
        Ok(Group(
          word: stage_word(first.stage),
          needs: attention(first.stage),
          tickets: run,
        ))
      [] -> Error(Nil)
    }
  })
}

/// The tickets that need a person, in reading order.
///
/// ## Examples
///
/// ```gleam
/// // project_board.needing(board)
/// ```
pub fn needing(board: Board) -> List(Ticket) {
  ordered(board.tickets)
  |> list.filter(fn(ticket) { attention(ticket.stage) == NeedsPerson })
}

/// The one line a board shows for the tickets that need nobody: that nothing
/// needs the person, and how many tickets are in each quiet stage. When the
/// board has more tickets than the page, it says so, because the rest were not
/// read.
///
/// ## Examples
///
/// ```gleam
/// // project_board.health_words(board)
/// // "Nothing needs you. 2 working, 1 queued."
/// ```
pub fn health_words(board: Board) -> String {
  let needing = list.length(needing(board))

  // The first sentence is the answer to the owner's question, and it comes
  // first whether or not anything is wrong.
  let lead = case needing {
    0 -> "Nothing needs you."
    1 -> "1 ticket needs you."
    count -> int.to_string(count) <> " tickets need you."
  }

  let quiet =
    ordered(board.tickets)
    |> list.filter(fn(ticket) { attention(ticket.stage) == NeedsNobody })
    |> groups
    |> list.map(fn(group) {
      int.to_string(list.length(group.tickets)) <> " " <> group.word
    })

  // A board with no quiet tickets has nothing to count after the sentence.
  let counts = case quiet {
    [] -> ""
    _ -> " " <> string.join(quiet, ", ") <> "."
  }

  lead <> counts <> beyond_words(board)
}

/// A sentence saying how much of the project this page does not show, or
/// nothing when the page holds every ticket the board counted.
fn beyond_words(board: Board) -> String {
  let shown = list.length(board.tickets) + board.unreadable

  // The daemon's total can exceed the page, because a board is paged and a
  // client reads the first page, and the sentence says the rest was not read.
  case board.total > shown {
    True ->
      " Showing "
      <> int.to_string(shown)
      <> " of "
      <> int.to_string(board.total)
      <> " tickets."
    False -> ""
  }
}

/// A ticket's title for a row, or the words for a ticket the daemon gave none.
///
/// ## Examples
///
/// ```gleam
/// // project_board.title_words(ticket)
/// ```
pub fn title_words(ticket: Ticket) -> String {
  case ticket.title {
    Some(title) if title != "" -> title
    Some(_) | None -> "(untitled)"
  }
}

/// How long ago a ticket's opening message arrived, in the largest whole unit,
/// or a question mark when the daemon did not say. A clock that reads earlier
/// than the message is shown as `now`, never as a negative age.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.age_words(Some(0), 7_200_000) == "2h"
/// assert project_board.age_words(None, 7_200_000) == "?"
/// ```
pub fn age_words(opened_ms: Option(Int), now_ms: Int) -> String {
  // An age the daemon did not send is unknown, which is not zero seconds.
  case opened_ms {
    None -> "?"
    Some(opened) -> {
      let seconds = int.max(0, now_ms - opened) / 1000

      // The largest whole unit is shown, so a row's age is two or three
      // characters wide.
      case seconds {
        s if s < 60 -> "now"
        s if s < 3600 -> int.to_string(s / 60) <> "m"
        s if s < 86_400 -> int.to_string(s / 3600) <> "h"
        s -> int.to_string(s / 86_400) <> "d"
      }
    }
  }
}

/// When a ticket was opened, as a phrase that reads whole: `opened 5m ago`,
/// `opened just now` for the first minute, and `opened at an unknown time` when
/// the daemon did not say. A caller that joined `opened`, the age and `ago`
/// itself drew `opened now ago`.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.opened_words(Some(0), 30_000) == "opened just now"
/// assert project_board.opened_words(Some(0), 300_000) == "opened 5m ago"
/// ```
pub fn opened_words(opened_ms: Option(Int), now_ms: Int) -> String {
  case opened_ms, age_words(opened_ms, now_ms) {
    None, _ -> "opened at an unknown time"
    Some(_), "now" -> "opened just now"
    Some(_), age -> "opened " <> age <> " ago"
  }
}

/// Why the ticket was allowed, in a sentence. The words state the basis the
/// daemon recorded and nothing more; a basis this client does not know is
/// shown as the daemon's word, never guessed.
///
/// ## Examples
///
/// ```gleam
/// let mandate = project_board.Mandate("explicit", "composer", "composer", "owner", "v1")
/// assert project_board.mandate_words(Some(mandate))
///   == "You asked for it in the composer. Policy v1."
/// ```
pub fn mandate_words(mandate: Option(Mandate)) -> String {
  case mandate {
    None -> "The daemon did not say why this ticket was allowed."
    Some(found) -> basis_words(found) <> policy_words(found)
  }
}

/// The words for a refused `projects.answer`, given the daemon's error code.
/// A stale answer says that the question changed and that nothing was
/// recorded, because that is the one refusal a person caused by being slow.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.answer_refusal_words("conflict")
///   == "The question changed while you were typing. Nothing was recorded; read the new question and answer again."
/// ```
pub fn answer_refusal_words(code: String) -> String {
  case code {
    "conflict" ->
      "The question changed while you were typing. Nothing was recorded; read the new question and answer again."
    "not_found" -> "That ticket no longer exists."
    "forbidden" -> "Only the owner can answer a project's questions."
    _ ->
      "The daemon refused the answer ("
      <> text_hygiene.single_line(code)
      <> ")."
  }
}

/// The words for a refused close. Every code is the daemon's, so only the ones
/// a client can act on are worded, and any other is shown made safe.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.close_refusal_words("not_found")
///   == "That ticket no longer exists."
/// ```
pub fn close_refusal_words(code: String) -> String {
  case code {
    "not_found" -> "That ticket no longer exists."
    "forbidden" -> "Only the owner can close a project's ticket."
    "bad_request" ->
      "That ticket cannot be closed: it has ended or was stopped."
    _ ->
      "The daemon refused the close (" <> text_hygiene.single_line(code) <> ")."
  }
}

/// The words for a delivery state.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.delivery_words(project_board.Failed)
///   == "did not reach the worker"
/// ```
pub fn delivery_words(delivery: Delivery) -> String {
  case delivery {
    Delivered -> "delivered"
    Waiting -> "waiting for a session"
    Failed -> "did not reach the worker"
    Recorded -> "recorded, not delivered"
    UnknownDelivery(word) -> word
  }
}

/// The sentence that says what a ticket's check made of its latest commit and,
/// for a failure, who has it. It names the commit by its first twelve
/// characters and says when it ran if the daemon knew.
///
/// ## Examples
///
/// ```gleam
/// // project_board.check_words(check, now_ms)
/// // "The check failed at 1234abcd5678, 3m ago. The check could not run as written, so the commit did not cause it, and the worker was not told."
/// ```
pub fn check_words(check: Check, now_ms: Int) -> String {
  // A check the daemon gave no time for is described without one, and not as
  // having just run.
  let when = case check.at_ms {
    Some(ran) ->
      case age_words(Some(ran), now_ms) {
        "now" -> ", just now"
        age -> ", " <> age <> " ago"
      }
    None -> ""
  }

  check_sentence(check, when)
}

/// `check_words` without the time, for a host that prints once and has no clock
/// to measure the age against. A line that said `just now` for a check that ran
/// an hour ago would be worse than one that said nothing of when.
///
/// ## Examples
///
/// ```gleam
/// // project_board.check_words_untimed(check)
/// // "The check failed at 1234abcd5678. No worker is handling it."
/// ```
pub fn check_words_untimed(check: Check) -> String {
  check_sentence(check, "")
}

/// The sentence, with the phrase for when the check ran or none.
fn check_sentence(check: Check, when: String) -> String {
  let at = string.slice(check.commit, 0, 12)

  // Each outcome the daemon names has a sentence of its own. One this client
  // does not know is quoted as sent and never guessed at.
  case check.outcome {
    CheckPassed -> "The check passed at " <> at <> when <> "."
    CheckOverridden ->
      "A person published " <> at <> " past the check" <> when <> "."
    CheckUnfinished ->
      followed(
        "The check gave no result at " <> at <> ".",
        option.unwrap(check.note, ""),
      )
    CheckWaiting ->
      followed(
        "The check has not run at " <> at <> ".",
        option.unwrap(check.note, ""),
      )
    CheckFailed ->
      followed(
        "The check failed at " <> at <> when <> ".",
        handling_words(check),
      )
    CheckUnknown(word) -> "The check reported " <> word <> " at " <> at <> "."
  }
}

/// A sentence and what follows it, with one space between them, or the
/// sentence alone when nothing follows, so no sentence ends in a stray space.
fn followed(sentence: String, rest: String) -> String {
  case rest {
    "" -> sentence
    _ -> sentence <> " " <> rest
  }
}

/// Who has a failed check, in a sentence.
fn handling_words(check: Check) -> String {
  case check.cause, check.handling {
    Some("environment"), _ ->
      "The check could not run as written, so the commit did not cause it, and the worker was not told."
    _, Some("worker") -> "The worker was sent back to it."
    _, Some("person") -> "No worker is handling it."
    _, _ -> ""
  }
}

// --- decoding ----------------------------------------------------------------

/// Builds a board from the fields of a body.
fn board_of(fields: List(#(String, JsonValue))) -> Result(Board, String) {
  // A board with no project or no revision cannot be compared with the one
  // already shown, so it is an error and not a board at revision zero.
  case text_in(fields, "project"), int_in(fields, "revision") {
    Some(project), Some(revision) -> {
      // A missing or malformed ticket list is an empty board, and the rows that
      // do not decode are counted below rather than dropped without a trace.
      let rows = case list.key_find(fields, "tickets") {
        Ok(json.Array(rows)) -> rows
        Ok(_) | Error(Nil) -> []
      }

      let tickets = list.filter_map(rows, ticket_row)
      Ok(Board(
        project: text_hygiene.single_line(project),
        revision:,
        total: option.lazy_unwrap(int_in(fields, "total"), fn() {
          list.length(rows)
        }),
        tickets:,
        unreadable: list.length(rows) - list.length(tickets),
        would: rows_in(fields, "would_have_done", would_row),
        decisions: rows_in(fields, "decisions", decision_row),
        router: router_in(fields),
        jev: jev_in(fields),
        rules: rules_in(fields),
        notes: notes_in(fields),
        overlaps: overlaps_in(fields),
        held: project_held.decode(json.Object(fields)),
        proposals: project_notebook.proposals(json.Object(fields)),
        remembered: project_notebook.notes(json.Object(fields)),
        reminders: project_notebook.reminders(json.Object(fields)),
        routines: project_routine.routines(json.Object(fields)),
      ))
    }
    None, _ -> Error("the board named no project")
    _, None -> Error("the board carried no revision")
  }
}

/// Builds a detail from the fields of a body.
fn detail_of(fields: List(#(String, JsonValue))) -> Result(Detail, String) {
  case
    text_in(fields, "project"),
    int_in(fields, "revision"),
    list.key_find(fields, "ticket")
  {
    Some(project), Some(revision), Ok(raw) ->
      case ticket_row(raw) {
        Ok(ticket) ->
          Ok(Detail(
            project: text_hygiene.single_line(project),
            revision:,
            ticket:,
            assignments: rows_in(fields, "assignments", assignment_row),
            inputs: rows_in(fields, "inputs", input_row),
          ))
        Error(Nil) -> Error("the ticket could not be addressed")
      }
    None, _, _ -> Error("the ticket named no project")
    _, None, _ -> Error("the ticket carried no revision")
    _, _, Error(Nil) -> Error("the reply carried no ticket")
  }
}

/// The rows of an array field that decode, in order. A row that does not is
/// left out.
fn rows_in(
  fields: List(#(String, JsonValue)),
  key: String,
  decode: fn(JsonValue) -> Result(row, Nil),
) -> List(row) {
  case list.key_find(fields, key) {
    Ok(json.Array(rows)) -> list.filter_map(rows, decode)
    Ok(_) | Error(Nil) -> []
  }
}

/// One ticket record. It needs an id it can address, and nothing else.
fn ticket_row(value: JsonValue) -> Result(Ticket, Nil) {
  use fields <- result.try(fields_of(value))
  use id <- result.map(addressable_id(fields))

  Ticket(
    id:,
    title: option.map(text_in(fields, "title"), text_hygiene.single_line),
    stage: stage_in(fields),
    session: option.map(text_in(fields, "session"), text_hygiene.single_line),
    runs_on: option.map(text_in(fields, "runs_on"), text_hygiene.single_line),
    mandate: mandate_in(fields),
    opened_ms: int_in(fields, "opened_ms"),
    question: question_in(fields),
    pull_request: option.map(
      text_in(fields, "pull_request"),
      text_hygiene.single_line,
    ),
    landed: landed_in(fields),
    failure: option.map(text_in(fields, "failure"), text_hygiene.single_line),
    actions: actions_in(fields),
    check: check_in(fields),
  )
}

/// Where the ticket's work was landed, when the record names a branch.
fn landed_in(fields: List(#(String, JsonValue))) -> Option(Landed) {
  let found = {
    use value <- result.try(list.key_find(fields, "landed"))
    use inner <- result.try(fields_of(value))
    use branch <- result.map(option.to_result(text_in(inner, "branch"), Nil))
    Landed(
      branch: text_hygiene.single_line(branch),
      commit: text_hygiene.single_line(option.unwrap(
        text_in(inner, "commit"),
        "",
      )),
    )
  }
  option.from_result(found)
}

/// The line that says which machine a ticket's worker runs on.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.runs_on_words("box/loom") == "Runs on box/loom"
/// ```
pub fn runs_on_words(place: String) -> String {
  "Runs on " <> place
}

/// The line that says where a ticket's work was landed. It names the commit,
/// because the ticket may have moved on since.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.landed_words(project_board.Landed("project/t-a", "0123456789abcdef"))
///   == "On your branch project/t-a at 0123456789ab"
/// ```
pub fn landed_words(landed: Landed) -> String {
  // A daemon that names no commit still names the branch.
  let at = case landed.commit {
    "" -> ""
    commit -> " at " <> string.slice(commit, 0, 12)
  }

  "On your branch " <> landed.branch <> at
}

/// The check result of a ticket record, when it has one that is an object.
fn check_in(fields: List(#(String, JsonValue))) -> Option(Check) {
  case list.key_find(fields, "check") {
    Ok(found) -> decode_check(found)
    Error(Nil) -> None
  }
}

/// Decodes one `check` object of a ticket record. A result with no commit is no
/// result: the words about it would name nothing, and neither would an object
/// that is not one.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.decode_check(json.Null) == None
/// ```
pub fn decode_check(value: JsonValue) -> Option(Check) {
  case value {
    json.Object(inner) ->
      case text_in(inner, "commit") {
        Some(commit) ->
          Some(Check(
            commit: text_hygiene.single_line(commit),
            outcome: check_outcome(safe_in(inner, "outcome")),
            at_ms: int_in(inner, "at_ms"),
            command: option.map(
              text_in(inner, "command"),
              text_hygiene.single_line,
            ),
            output: option.map(text_in(inner, "output"), text_hygiene.multiline),
            cause: option.map(text_in(inner, "cause"), text_hygiene.single_line),
            handling: option.map(
              text_in(inner, "handling"),
              text_hygiene.single_line,
            ),
            note: option.map(text_in(inner, "note"), text_hygiene.single_line),
          ))
        None -> None
      }
    json.Array(_)
    | json.String(_)
    | json.Int(_)
    | json.Float(_)
    | json.Bool(_)
    | json.Null -> None
  }
}

/// Reads a check outcome's word.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.check_outcome("failed") == project_board.CheckFailed
/// ```
pub fn check_outcome(word: String) -> CheckOutcome {
  case word {
    "passed" -> CheckPassed
    "failed" -> CheckFailed
    "overridden" -> CheckOverridden
    "unfinished" -> CheckUnfinished
    "waiting" -> CheckWaiting
    other -> CheckUnknown(text_hygiene.single_line(other))
  }
}

/// The actions a ticket lists. A field that is missing or is not a list of
/// words lists none.
fn actions_in(fields: List(#(String, JsonValue))) -> List(Action) {
  case list.key_find(fields, "actions") {
    Ok(json.Array(words)) ->
      list.filter_map(words, fn(each) {
        case each {
          json.String(word) -> Ok(parse_action(word))
          json.Array(_)
          | json.Object(_)
          | json.Int(_)
          | json.Float(_)
          | json.Bool(_)
          | json.Null -> Error(Nil)
        }
      })
    Ok(_) | Error(Nil) -> []
  }
}

/// Reads an action word.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.parse_action("close") == project_board.CanClose
/// ```
pub fn parse_action(word: String) -> Action {
  case word {
    "answer" -> CanAnswer
    "close" -> CanClose
    "retry" -> CanRetry
    "recheck" -> CanRecheck
    "publish" -> CanPublish
    "land" -> CanLand
    "stop" -> CanStop
    other -> UnknownAction(text_hygiene.single_line(other))
  }
}

/// Whether the daemon lists an action for the ticket.
///
/// ## Examples
///
/// ```gleam
/// // project_board.offers(ticket, project_board.CanClose)
/// ```
pub fn offers(ticket: Ticket, wanted: Action) -> Bool {
  list.contains(ticket.actions, wanted)
}

/// The fields of a value that is an object.
fn fields_of(value: JsonValue) -> Result(List(#(String, JsonValue)), Nil) {
  case value {
    json.Object(fields) -> Ok(fields)
    json.Array(_)
    | json.String(_)
    | json.Int(_)
    | json.Float(_)
    | json.Bool(_)
    | json.Null -> Error(Nil)
  }
}

/// The `id` of a record, when it is one this client will address.
fn addressable_id(fields: List(#(String, JsonValue))) -> Result(String, Nil) {
  case text_in(fields, "id") {
    Some(id) ->
      case addressable(id) {
        True -> Ok(id)
        False -> Error(Nil)
      }
    None -> Error(Nil)
  }
}

/// The stage of a record. A record with none has a stage no client knows, and
/// is drawn as unknown.
fn stage_in(fields: List(#(String, JsonValue))) -> Stage {
  case text_in(fields, "stage") {
    Some(word) -> parse_stage(word)
    None -> UnknownStage("")
  }
}

/// Whether an id is one this client will put in a command or an address: not
/// empty, not long, and made of the characters the daemon's own ids use.
fn addressable(id: String) -> Bool {
  id != ""
  && string.drop_start(id, id_limit) == ""
  && list.all(string.to_graphemes(id), fn(grapheme) {
    string.contains(
      "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-.:",
      grapheme,
    )
  })
}

/// The mandate of a ticket record, when it has one that is an object.
fn mandate_in(fields: List(#(String, JsonValue))) -> Option(Mandate) {
  case list.key_find(fields, "mandate") {
    Ok(json.Object(inner)) ->
      Some(Mandate(
        strength: safe_in(inner, "strength"),
        via: safe_in(inner, "via"),
        source: safe_in(inner, "source"),
        actor: safe_in(inner, "actor"),
        policy_version: safe_in(inner, "policy_version"),
      ))
    Ok(_) | Error(Nil) -> None
  }
}

/// The open question of a ticket record. A question with no usable sequence
/// number cannot be answered, so it is treated as no question.
fn question_in(fields: List(#(String, JsonValue))) -> Option(Question) {
  case list.key_find(fields, "question") {
    Ok(json.Object(inner)) ->
      option.map(int_in(inner, "seq"), fn(seq) {
        Question(
          seq:,
          text: text_hygiene.multiline(option.unwrap(text_in(inner, "text"), "")),
          options: options_in(inner),
        )
      })
    Ok(_) | Error(Nil) -> None
  }
}

/// The options a worker offered, keeping the ones that are text.
fn options_in(question: List(#(String, JsonValue))) -> List(String) {
  case list.key_find(question, "options") {
    Ok(json.Array(options)) ->
      list.filter_map(options, fn(each) {
        case each {
          json.String(word) -> Ok(text_hygiene.single_line(word))
          json.Object(_)
          | json.Array(_)
          | json.Int(_)
          | json.Float(_)
          | json.Bool(_)
          | json.Null -> Error(Nil)
        }
      })
    Ok(_) | Error(Nil) -> []
  }
}

/// One assignment row.
fn assignment_row(value: JsonValue) -> Result(Assignment, Nil) {
  case value {
    json.Object(fields) ->
      case int_in(fields, "seq") {
        Some(seq) ->
          Ok(Assignment(
            seq:,
            session: option.map(
              text_in(fields, "session"),
              text_hygiene.single_line,
            ),
            status: safe_in(fields, "status"),
          ))
        None -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// The words of a "would have done" row: the rule that matched, who wrote the
/// message and where it starts. Both hosts draw this line.
///
/// ## Examples
///
/// ```gleam
/// let each = project_board.Would("gh-c-1", "ci", "alice", "CI failure", None)
/// assert project_board.would_words(each) == "ci: alice: CI failure"
/// ```
pub fn would_words(each: Would) -> String {
  each.rule <> ": " <> each.actor <> ": " <> each.text
}

/// One "would have done" row. It needs a trigger id to show, and nothing else.
fn would_row(value: JsonValue) -> Result(Would, Nil) {
  use fields <- result.try(fields_of(value))
  use trigger <- result.map(option.to_result(text_in(fields, "trigger"), Nil))
  Would(
    trigger: text_hygiene.single_line(trigger),
    rule: safe_in(fields, "rule"),
    actor: safe_in(fields, "actor"),
    text: text_hygiene.single_line(safe_in(fields, "text"))
      |> string.slice(0, would_text_limit),
    link: option.map(text_in(fields, "link"), text_hygiene.single_line),
  )
}

/// The overlap report of a board. One that is missing, `null` or malformed is a
/// report of nothing.
fn overlaps_in(fields: List(#(String, JsonValue))) -> Overlaps {
  let inner =
    list.key_find(fields, "overlaps")
    |> result.try(fields_of)
    |> result.unwrap([])
  let pairs = rows_in(inner, "pairs", overlap_row)
  Overlaps(
    pairs:,
    total: option.lazy_unwrap(int_in(inner, "total"), fn() {
      list.length(pairs)
    }),
    unread: option.unwrap(int_in(inner, "unread"), 0),
  )
}

/// One overlapping pair. It needs two tickets it can address and a file.
fn overlap_row(value: JsonValue) -> Result(Overlap, Nil) {
  use fields <- result.try(fields_of(value))
  let files =
    rows_in(fields, "files", fn(each) {
      case each {
        json.String(path) -> Ok(text_hygiene.single_line(path))
        json.Array(_)
        | json.Object(_)
        | json.Int(_)
        | json.Float(_)
        | json.Bool(_)
        | json.Null -> Error(Nil)
      }
    })

  // A pair is two tickets, so a row that names any other number is left out.
  case rows_in(fields, "tickets", party_row), files {
    [left, right], [_, ..] ->
      Ok(
        Overlap(
          left:,
          right:,
          files:,
          file_count: option.unwrap(int_in(fields, "file_count"), 0)
            |> int.max(list.length(files)),
          merge: case text_in(fields, "merge") {
            Some("clean") -> MergesCleanly
            Some("conflict") -> Conflicts
            Some(_) | None -> MergeUnknown
          },
        ),
      )
    _, _ -> Error(Nil)
  }
}

/// One ticket of a pair.
fn party_row(value: JsonValue) -> Result(Party, Nil) {
  use fields <- result.try(fields_of(value))
  use id <- result.map(addressable_id(fields))
  Party(
    id:,
    title: option.map(text_in(fields, "title"), text_hygiene.single_line),
  )
}

/// The words for one ticket of a pair: its title, or its id when it has none.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.party_words(project_board.Party("t-1", None)) == "t-1"
/// ```
pub fn party_words(party: Party) -> String {
  case party.title {
    None | Some("") -> party.id
    Some(title) -> title
  }
}

/// What two overlapping tickets do to each other, in words that follow their
/// names. Both hosts draw this line.
///
/// ## Examples
///
/// ```gleam
/// // project_board.overlap_words(pair)
/// // "Conflict when merged. Both change src/a.gleam and 2 more files."
/// ```
pub fn overlap_words(pair: Overlap) -> String {
  // A merge the daemon can't vouch for is left unsaid.
  let lead = case pair.merge {
    Conflicts -> "Conflict when merged. "
    MergesCleanly -> "Merge cleanly. "
    MergeUnknown -> ""
  }

  // The daemon names a few files and counts them all.
  let more = case pair.file_count - list.length(pair.files) {
    0 -> ""
    1 -> " and 1 more file"
    count -> " and " <> int.to_string(count) <> " more files"
  }

  lead <> "Both change " <> string.join(pair.files, ", ") <> more <> "."
}

/// What the report leaves out, a sentence each: pairs past the ones listed and
/// tickets that could not be compared.
///
/// ## Examples
///
/// ```gleam
/// assert project_board.overlap_gaps(project_board.Overlaps([], 0, 0)) == []
/// ```
pub fn overlap_gaps(found: Overlaps) -> List(String) {
  let listed = list.length(found.pairs)

  // The daemon lists only the first pairs and counts them all.
  let unlisted = case found.total > listed {
    True -> [
      "Showing "
      <> int.to_string(listed)
      <> " of "
      <> int.to_string(found.total)
      <> " pairs.",
    ]
    False -> []
  }

  // One ticket or several, or nothing when every one was compared.
  let unread = case found.unread {
    0 -> []
    1 -> ["1 ticket could not be compared with the others."]
    count -> [
      int.to_string(count) <> " tickets could not be compared with the others.",
    ]
  }

  list.append(unlisted, unread)
}

/// One routing decision. It needs a trigger and a word.
fn decision_row(value: JsonValue) -> Result(Decision, Nil) {
  use fields <- result.try(fields_of(value))
  use trigger <- result.try(option.to_result(text_in(fields, "trigger"), Nil))
  use decision <- result.map(option.to_result(text_in(fields, "decision"), Nil))
  Decision(
    trigger: text_hygiene.single_line(trigger),
    ticket: option.then(text_in(fields, "ticket"), fn(id) {
      case addressable(id) {
        True -> Some(id)
        False -> None
      }
    }),
    decision: text_hygiene.single_line(decision),
    at_ms: int_in(fields, "at_ms"),
    decider: safe_in(fields, "decider"),
    model: option.map(text_in(fields, "model"), text_hygiene.single_line),
    probability: int_in(fields, "probability"),
    reason: option.map(text_in(fields, "reason"), text_hygiene.single_line),
    fallback: option.map(text_in(fields, "fallback"), text_hygiene.single_line),
    service: option.map(text_in(fields, "service"), text_hygiene.single_line),
  )
}

/// The router's state, when the board carries one.
fn router_in(fields: List(#(String, JsonValue))) -> Option(Router) {
  case list.key_find(fields, "router") {
    Ok(json.Object(inner)) ->
      Some(Router(
        phase: safe_in(inner, "phase"),
        queued: option.unwrap(int_in(inner, "queued"), 0),
        offered: option.unwrap(int_in(inner, "offered"), 0),
        asking: option.map(text_in(inner, "asking"), text_hygiene.single_line),
      ))
    Ok(_) | Error(Nil) -> None
  }
}

/// The daemon's Jev counts, when the board carries them.
fn jev_in(fields: List(#(String, JsonValue))) -> Option(JevUse) {
  case list.key_find(fields, "jev") {
    Ok(json.Object(inner)) ->
      Some(JevUse(
        requests: count_in(inner, "requests"),
        answered: count_in(inner, "answered"),
        unreachable: count_in(inner, "unreachable"),
        malformed: count_in(inner, "malformed"),
        elapsed_ms: count_in(inner, "elapsed_ms"),
        input_tokens: count_in(inner, "input_tokens"),
        fallbacks: fallbacks_in(inner),
      ))
    Ok(_) | Error(Nil) -> None
  }
}

/// A count field, or zero when it is absent, not an integer or negative.
fn count_in(fields: List(#(String, JsonValue)), key: String) -> Int {
  int.max(0, option.unwrap(int_in(fields, key), 0))
}

/// The fallback counts by reason, in the order sent. A reason that is not a
/// count is left out, and each word is made safe to draw.
fn fallbacks_in(fields: List(#(String, JsonValue))) -> List(#(String, Int)) {
  case list.key_find(fields, "fallbacks") {
    Ok(json.Object(reasons)) ->
      list.filter_map(reasons, fn(entry) {
        case entry.1 {
          json.Int(number) if number > 0 ->
            Ok(#(text_hygiene.single_line(entry.0), number))
          _ -> Error(Nil)
        }
      })
    Ok(_) | Error(Nil) -> []
  }
}

/// Jev's counts in a sentence: how many requests, how many failed, the average
/// time and the input tokens billed, and then the triggers it left to the
/// router with the reason for each. These are since the daemon started.
///
/// ## Examples
///
/// ```gleam
/// let seen = project_board.JevUse(2, 1, 1, 0, 300, 90, [#("low_clarity", 3)])
/// assert project_board.jev_words(seen)
///   == "Jev since the daemon started: 2 requests, 1 failed, 150 ms each, 90 input tokens. Left to the router: low clarity 3."
/// ```
pub fn jev_words(seen: JevUse) -> String {
  let failed = seen.unreachable + seen.malformed

  // A daemon that has sent nothing has no average to claim.
  let each = case seen.requests {
    0 -> ""
    sent -> ", " <> int.to_string(seen.elapsed_ms / sent) <> " ms each"
  }

  // The fallbacks are named only when there are some.
  let left = case seen.fallbacks {
    [] -> ""
    reasons ->
      " Left to the router: "
      <> string.join(
        list.map(reasons, fn(reason) {
          string.replace(reason.0, "_", " ") <> " " <> int.to_string(reason.1)
        }),
        ", ",
      )
      <> "."
  }

  "Jev since the daemon started: "
  <> int.to_string(seen.requests)
  <> " requests, "
  <> int.to_string(failed)
  <> " failed"
  <> each
  <> ", "
  <> int.to_string(seen.input_tokens)
  <> " input tokens."
  <> left
}

/// A decision in a sentence: what became of a trigger and who decided it. The
/// words are fixed here, one for each of the daemon's, and a word this client does
/// not know is drawn as the daemon spelled it.
///
/// ## Examples
///
/// ```gleam
/// let each = project_board.Decision("tr-1", None, "accepted", None, "model", None, None, None, None, None)
/// assert project_board.decision_words(each) == "Opened a ticket, decided by the router"
/// ```
pub fn decision_words(each: Decision) -> String {
  // Each of the daemon's decision words has one fixed sentence; any other is
  // kept as sent.
  let what = case each.decision {
    "accepted" -> "Opened a ticket"
    "attached" -> "Attached to a ticket"
    "resumed" -> "Resumed a ticket"
    "ignored" -> "Ignored"
    "answered" -> "Answered"
    "would_accept" -> "Would have been accepted (observe mode)"
    other -> other
  }

  what <> ", " <> decider_words(each)
}

/// Who decided, and for a Jev decision on what model and with what share, and for
/// a router decision after Jev why Jev left it.
fn decider_words(each: Decision) -> String {
  // A local service answers Jev's questions and is not Jev.
  let who = case each.service {
    Some("local") -> "the local decision service"
    _ -> "Jev"
  }

  // The model and the share are shown when the daemon sent them.
  case each.decider, each.model, each.probability, each.fallback {
    "jev", Some(model), Some(points), _ ->
      "decided by " <> who <> " (" <> model <> ", " <> percent(points) <> ")"
    "jev", Some(model), None, _ -> "decided by " <> who <> " (" <> model <> ")"
    "jev", None, _, _ -> "decided by " <> who
    "model", _, _, Some(why) -> "decided by the router, which Jev left: " <> why
    "model", _, _, None -> "decided by the router"
    other, _, _, _ -> "decided by " <> other
  }
}

/// Basis points as a whole percent.
fn percent(points: Int) -> String {
  int.to_string(points / 100) <> "%"
}

/// The rules of every source on the board, in the order sent. A source or a
/// rule that does not decode is left out.
fn rules_in(fields: List(#(String, JsonValue))) -> List(Rule) {
  rows_in(fields, "sources", source_rules)
  |> list.flatten
}

/// The note of every source on the board, in the order sent. A source with no
/// note, an empty one or one that is not text adds nothing, so the board never
/// draws a blank line for a source that is working.
fn notes_in(fields: List(#(String, JsonValue))) -> List(String) {
  rows_in(fields, "sources", fn(value) {
    use source <- result.try(fields_of(value))

    // A note that is only whitespace says nothing, so it is dropped with the
    // missing ones rather than drawn as a blank paragraph.
    case string.trim(safe_in(source, "note")) {
      "" -> Error(Nil)
      note -> Ok(note)
    }
  })
}

fn source_rules(value: JsonValue) -> Result(List(Rule), Nil) {
  use fields <- result.map(fields_of(value))
  rows_in(fields, "rules", rule_row)
}

/// One rule of a source. It needs a name to be shown, and every other field
/// has a plain default, so a daemon that sends less still draws the rule.
fn rule_row(value: JsonValue) -> Result(Rule, Nil) {
  use fields <- result.try(fields_of(value))
  use name <- result.map(option.to_result(text_in(fields, "name"), Nil))

  // The verdict object is absent from a daemon that predates it, and then the
  // rule shows no verdict rather than a guess.
  let verdict = case list.key_find(fields, "verdict") {
    Ok(json.Object(inner)) -> inner
    Ok(_) | Error(Nil) -> []
  }

  Rule(
    name: text_hygiene.single_line(name),
    mode: safe_in(fields, "mode"),
    verdict: safe_in(verdict, "state"),
    words: safe_in(verdict, "words"),
    labelled: option.unwrap(int_in(verdict, "labelled"), 0),
    needed: option.unwrap(int_in(verdict, "needed"), 0),
    run: run_in(fields),
  )
}

/// A rule's live run. The field is null before the first run and after a
/// restart, and absent from a daemon that predates it; both read as none. A
/// state other than `running` is an ended run, and its word is kept as sent.
fn run_in(fields: List(#(String, JsonValue))) -> Option(Run) {
  // Only an object can hold a run; a null, a missing key and any other shape
  // all mean the rule has none to show.
  case list.key_find(fields, "run") {
    Ok(json.Object(inner)) -> {
      let calls = option.unwrap(int_in(inner, "calls"), 0)
      let tokens = option.unwrap(int_in(inner, "tokens"), 0)

      // A run with no state cannot be told apart from a run that never
      // happened, so it is drawn as none.
      case text_in(inner, "state") {
        None -> None
        Some("running") ->
          Some(RunGoing(
            done: option.unwrap(int_in(inner, "done"), 0),
            of: option.unwrap(int_in(inner, "of"), 0),
            calls:,
            tokens:,
          ))
        Some(state) ->
          Some(RunOver(
            state: text_hygiene.single_line(state),
            words: safe_in(inner, "words"),
            calls:,
            tokens:,
          ))
      }
    }
    Ok(_) | Error(Nil) -> None
  }
}

/// The notice for the reply of an accepted `projects.verdict`. A replay reply
/// carries the finding and a live reply says the run started; both carry the
/// daemon's `words`, which are shown as sent. A reply with no words gets a
/// plain statement of what was asked.
///
/// ## Examples
///
/// ```gleam
/// let reply = json.Object([#("words", json.String("Started."))])
/// assert project_board.verdict_reply_words(project_board.Live, "ci", reply)
///   == "Live verdict on ci running. Started."
/// ```
pub fn verdict_reply_words(
  lane: Lane,
  rule: String,
  reply: JsonValue,
) -> String {
  // A reply that is not an object carries no words, and the lead alone is the
  // notice.
  let words = case reply {
    json.Object(fields) -> safe_in(fields, "words")
    _ -> ""
  }

  // A live reply is `state: running`, not a finding, so it is not worded as
  // one.
  let lead = case lane {
    Live -> "Live verdict on " <> rule <> " running."
    Replay -> "Replay verdict on " <> rule <> " recorded."
  }

  // The daemon's sentence follows the lead when it sent one.
  case words {
    "" -> lead
    sentence -> lead <> " " <> sentence
  }
}

/// Reads the reply of `projects.labels`.
///
/// ## Examples
///
/// ```gleam
/// let labels = project_board.decode_labels(reply)
/// ```
pub fn decode_labels(value: JsonValue) -> Result(Labels, String) {
  // A reply that is not an object, or that names no rule, cannot be filed
  // against the page being labelled.
  case value {
    json.Object(fields) ->
      case text_in(fields, "rule") {
        None -> Error("the labels named no rule")
        Some(rule) ->
          Ok(Labels(
            rule: text_hygiene.single_line(rule),
            labelled: option.unwrap(int_in(fields, "labelled"), 0),
            needed: option.unwrap(int_in(fields, "needed"), 0),
            candidates: rows_in(fields, "triggers", candidate_row),
          ))
      }
    _ -> Error("the labels were not an object")
  }
}

/// One trigger waiting for a label. It needs an id to be judged, and its text
/// is cut to one line, so a hostile message cannot take over the screen.
fn candidate_row(value: JsonValue) -> Result(Candidate, Nil) {
  use fields <- result.try(fields_of(value))
  use trigger <- result.map(option.to_result(text_in(fields, "trigger"), Nil))
  Candidate(
    trigger: text_hygiene.single_line(trigger),
    actor: safe_in(fields, "actor"),
    text: text_hygiene.single_line(safe_in(fields, "text"))
      |> string.slice(0, would_text_limit),
    recorded: safe_in(fields, "recorded"),
  )
}

/// A rule's line on the board: its name and mode, then where its verdict
/// stands and the labelled count against what is needed. The sentence a pass
/// makes is the daemon's, in `Rule.words`.
///
/// ## Examples
///
/// ```gleam
/// let each = project_board.Rule("ci", "observe", "none", "No verdict yet.", 12, 30)
/// assert project_board.rule_words(each)
///   == "ci: observe, no verdict, 12 of 30 labelled"
/// ```
pub fn rule_words(each: Rule) -> String {
  each.name
  <> ": "
  <> each.mode
  <> ", "
  <> verdict_words(each.verdict)
  <> ", "
  <> int.to_string(each.labelled)
  <> " of "
  <> int.to_string(each.needed)
  <> " labelled"
}

/// A verdict state in words. A state this client does not know is shown as the
/// daemon's word, never guessed.
fn verdict_words(state: String) -> String {
  case state {
    "none" -> "no verdict"
    "failing" -> "verdict failing"
    "stale" -> "verdict stale"
    "replay_only" -> "replay passed"
    "current" -> "verdict passing"
    other -> "verdict " <> other
  }
}

/// One input row.
fn input_row(value: JsonValue) -> Result(Input, Nil) {
  case value {
    json.Object(fields) ->
      case text_in(fields, "trigger") {
        Some(trigger) ->
          Ok(Input(
            trigger: text_hygiene.single_line(trigger),
            delivery: delivery_in(fields),
            source: option.map(
              text_in(fields, "source"),
              text_hygiene.single_line,
            ),
            actor: option.map(
              text_in(fields, "actor"),
              text_hygiene.single_line,
            ),
            text: option.map(text_in(fields, "text"), text_hygiene.multiline),
            line: case list.key_find(fields, "line") {
              Ok(json.Int(line)) -> Some(line)
              Ok(_) | Error(Nil) -> None
            },
            marks: project_reactions.decode(fields),
          ))
        None -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// The delivery word of an input row.
fn delivery_in(fields: List(#(String, JsonValue))) -> Delivery {
  case text_in(fields, "delivery") {
    Some("delivered") -> Delivered
    Some("waiting") -> Waiting
    Some("failed") -> Failed
    Some("recorded") -> Recorded
    Some(other) -> UnknownDelivery(text_hygiene.single_line(other))
    None -> UnknownDelivery("unknown")
  }
}

/// The id of a `projects.list` row whose workspace is the one asked for.
fn project_row(row: JsonValue, workspace: String) -> Result(String, Nil) {
  case row {
    json.Object(fields) ->
      case text_in(fields, "workspace"), text_in(fields, "id") {
        Some(found), Some(id) if found == workspace -> Ok(id)
        _, _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// The workspace a `projects.list` row names.
fn row_workspace(row: JsonValue) -> Result(String, Nil) {
  case row {
    json.Object(fields) -> text_in(fields, "workspace") |> option.to_result(Nil)
    _ -> Error(Nil)
  }
}

/// A text field, or none when it is absent or not text.
fn text_in(fields: List(#(String, JsonValue)), key: String) -> Option(String) {
  case list.key_find(fields, key) {
    Ok(json.String(text)) -> Some(text)
    Ok(_) | Error(Nil) -> None
  }
}

/// A text field made safe to draw; empty when it is absent, for the fields
/// whose absence a sentence already covers.
fn safe_in(fields: List(#(String, JsonValue)), key: String) -> String {
  case text_in(fields, key) {
    Some(text) -> text_hygiene.single_line(text)
    None -> ""
  }
}

/// An integer field, or none when it is absent or not an integer.
fn int_in(fields: List(#(String, JsonValue)), key: String) -> Option(Int) {
  case list.key_find(fields, key) {
    Ok(json.Int(number)) -> Some(number)
    Ok(_) | Error(Nil) -> None
  }
}

// --- ordering ----------------------------------------------------------------

/// How urgent a stage is, lower first. The person stages follow the order of
/// the design note's table, a person stage this client does not know follows
/// the ones it does, and then the quiet stages.
fn rank(stage: Stage) -> Int {
  case stage {
    PersonDelivery -> 0
    PersonAnswer -> 1
    PersonReview -> 2
    PersonCheck -> 3
    PersonBlocked -> 4
    PersonFailed -> 5
    UnknownStage(_) ->
      case attention(stage) {
        NeedsPerson -> 6
        NeedsNobody -> 11
      }
    Queued -> 7
    Idle -> 8
    Working -> 9
    Ended(_) -> 10
  }
}

/// Newest first by the time the opening message arrived; a ticket with no
/// known time comes after those with one, and ties break on the id so the
/// order never depends on the order the daemon sent.
fn newest_first(a: Ticket, b: Ticket) -> order.Order {
  case a.opened_ms, b.opened_ms {
    Some(x), Some(y) ->
      case int.compare(y, x) {
        order.Eq -> string.compare(a.id, b.id)
        other -> other
      }
    Some(_), None -> order.Lt
    None, Some(_) -> order.Gt
    None, None -> string.compare(a.id, b.id)
  }
}

// --- words -------------------------------------------------------------------

/// The sentence for how the mandate arose.
fn basis_words(mandate: Mandate) -> String {
  let who = named(mandate.actor, "someone")
  let place = named(mandate.source, "a source")

  // Each basis the daemon names has a sentence of its own. A basis this
  // client does not know is quoted as the daemon sent it and never guessed at.
  case mandate.via {
    "composer" -> "You asked for it in the composer."
    "addressed" -> who <> " addressed the project on " <> place <> "."
    "follow_up" -> who <> " followed up on " <> place <> "."
    "overheard" ->
      "The router inferred it from a message by "
      <> who
      <> " on "
      <> place
      <> " that was not addressed to the project."
    "automation" -> "An automation on " <> place <> " fired it."
    "rule" -> "A rule on " <> place <> " allowed it."
    "" -> "The daemon did not say how it was allowed."
    other -> "Allowed by a basis this client does not know (" <> other <> ")."
  }
}

/// The policy version, as a trailing sentence when the daemon sent one.
fn policy_words(mandate: Mandate) -> String {
  case mandate.policy_version {
    "" -> ""
    version -> " Policy " <> version <> "."
  }
}

/// A name for a sentence, or a fallback word when the daemon sent none.
fn named(name: String, fallback: String) -> String {
  case name {
    "" -> fallback
    _ -> name
  }
}
