//// What the project actor writes beside the engine's events: the host
//// records, and the jobs that an event's effects become.
////
//// The engine's events carry references and no text. A trigger's body, a
//// worker's question and a router's reply have to live somewhere, and the
//// ledger is the one durable place the actor owns, so they are written into
//// the same ordered history as host records, each a JSON object with a `host`
//// field that no engine event has. Replaying the ledger folds the engine
//// events through `engine.apply` and rebuilds the text tables from the host
//// records, so the two agree because they come from one sequence.
////
//// A `Job` is the other half: the engine's `Effect` reduced to what the
//// actor needs to perform it again after a restart. Each job has a kind and a
//// key derived from the event that caused it (`project_ledger.EffectDraft`),
//// so writing the same intent twice leaves one row.
////
//// ## Flow
////
//// `encode_event` and `encode_record` write a line, and `decode_line` reads
//// either kind back at boot. `drafts` turns an event's effects into outbox rows,
//// one `draft` each, and `job` reads a row back when it is due.

import client/project_reactions
import client/project_routines
import client/project_starts
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None}
import gleam/string
import project/codec
import project/event.{type Effect, type Event}
import project/policy
import storage/project_ledger

/// A line of the ledger: an engine event, or something the host recorded.
pub type Line {
  /// An event the engine applied.
  Engine(event: Event)

  /// A host record.
  Host(record: Record)
}

/// The purpose a `ReplyQueued` carries when it answers a post of the owner's.
/// Its text is for the project's conversation and has no outbox row.
pub const answer_purpose = "answer"

/// What the owner decided about a reply held for them.
pub type ReplyRuling {
  /// Post it to the thread it answers.
  SendReply

  /// Drop it. Nothing is posted.
  DiscardReply
}

/// What the owner decided about a setting the router proposed.
pub type ProposalRuling {
  /// The project takes the value.
  Approve

  /// It does not, and the router is not to propose it again.
  Decline
}

/// What the host records beside the engine's events.
pub type Record {
  /// The body of a trigger and the attribution its source gave. The engine
  /// stores the trigger's identity and the host stores what it said.
  TriggerText(
    /// The trigger.
    trigger: String,
    /// The source's name.
    source: String,
    /// The actor the source names.
    actor: String,
    /// The text.
    body: String,
  )

  /// The question a worker asked beside a `waiting` report.
  QuestionText(
    /// The ticket.
    ticket: String,
    /// The question's sequence number, as the engine recorded it.
    question: Int,
    /// The text.
    body: String,
  )

  /// A reply the router queued.
  ReplyQueued(
    /// The trigger answered.
    subject: String,
    /// The purpose word.
    purpose: String,
    /// The text.
    body: String,
  )

  /// A held reply to a relayed message was ruled on. It is a line of the ledger,
  /// and not only a row's time, because the relay reads the reply in the order
  /// of these lines.
  RelayReplySettled(
    /// The reply's key.
    key: String,
    /// The ruling.
    ruling: ReplyRuling,
    /// Who ruled: `owner`, or `setting` when the relay's table lets it go.
    by: String,
  )

  /// A relay said that it has stored what the project had for it, up to and
  /// including one item.
  RelayRead(
    /// The relay.
    source: String,
    /// The last item's ledger line.
    seq: Int,
    /// The last item's place in that line.
    place: Int,
  )

  /// The router started a thread or a hand-off for a relay to post. It waits until
  /// a `RelayReplySettled` lets it go.
  StartWritten(
    /// The relay.
    source: String,
    /// What it is to post.
    post: project_starts.Post,
  )

  /// A relay reported what became of one.
  StartMoved(
    /// The relay.
    source: String,
    /// The start's id.
    post: String,
    /// What became of it.
    outcome: project_starts.Outcome,
    /// Who did it, as the relay names them.
    by: Option(String),
  )

  /// A relayed message came back about one.
  StartHeard(
    /// The start's id.
    post: String,
    /// The message's trigger.
    trigger: String,
  )

  /// The router was told how these ended.
  StartsTold(
    /// The ids.
    posts: List(String),
  )

  /// The router wrote to the owner without being asked. It is for the project's
  /// conversation, which keeps it from this line on.
  OwnerTold(
    /// The message's id, which an open question is known by.
    id: String,
    /// The text.
    body: String,
    /// The ticket it is about.
    ticket: Option(String),
    /// Whether it wants an answer.
    intent: event.Intent,
    /// The answers it suggests.
    options: List(String),
    /// Which of them the router would pick.
    recommended: Option(Int),
  )

  /// The router asked to be woken later with its own words.
  ReminderSet(
    /// The reminder's id.
    id: String,
    /// What the router told itself.
    text: String,
    /// When it next fires, in milliseconds since the epoch.
    due_ms: Int,
    /// How long after each firing it fires again, or none for one that fires
    /// once.
    every_ms: Option(Int),
    /// When a repeating reminder stops.
    until_ms: Int,
    /// Who set it, `owner` or `router`.
    by: String,
  )

  /// A reminder was sent to the router.
  ReminderFired(
    /// The reminder.
    id: String,
    /// When.
    at_ms: Int,
  )

  /// A reminder was taken back.
  ReminderDropped(
    /// The reminder.
    id: String,
  )

  /// Somebody asked for a code routine (protocol-change/161). It runs nothing
  /// until a `RoutineApproved` follows.
  RoutineProposed(
    /// The routine's id.
    id: String,
    /// What it would run. It never changes.
    program: project_routines.Program,
    /// Who asked, `owner` or `router`.
    by: String,
    /// When.
    at_ms: Int,
  )

  /// The owner let a routine run, for the first time or after it had stopped.
  RoutineApproved(
    /// The routine.
    id: String,
    /// The owner's principal.
    by: String,
    /// When.
    at_ms: Int,
  )

  /// A routine was declined or removed.
  RoutineDropped(
    /// The routine.
    id: String,
    /// Who did it.
    by: String,
  )

  /// A run began. It is written before anything is run, so a restart in between
  /// loses the run and never repeats it.
  RoutineStarted(
    /// The routine.
    id: String,
    /// When.
    at_ms: Int,
  )

  /// A run ended.
  RoutineEnded(
    /// The routine.
    id: String,
    /// Which run.
    run: Int,
    /// When.
    at_ms: Int,
    /// How it went.
    outcome: project_routines.Outcome,
  )

  /// The router was told what a routine had for it.
  RoutineTold(
    /// The routine.
    id: String,
  )

  /// A server showed a tool the owner lets the router call, in a form the project
  /// did not know (protocol-change/165). The first is used and a later one waits.
  LookupSeen(
    /// The name the router calls the tool by.
    name: String,
    /// The form's digest.
    digest: String,
    /// What the form says.
    text: String,
  )

  /// The owner accepted the form that waited.
  LookupAccepted(
    /// The name the router calls the tool by.
    name: String,
    /// The digest of the form they read.
    digest: String,
    /// The owner's principal.
    by: String,
    /// When.
    at_ms: Int,
  )

  /// The router asked for this ticket's worker to run on the machine that owns
  /// the project, whatever `workers_on` says.
  KeptHere(
    /// The ticket.
    ticket: String,
  )

  /// A worker handed an input back.
  HandedBack(
    /// The ticket.
    ticket: String,
    /// The input.
    trigger: String,
    /// The worker's reason.
    reason: String,
  )

  /// The actor queued a recovery note for an assignment that a restart
  /// interrupted. The record is what makes a second restart queue none: the
  /// pair is in the history, and replay puts it in the actor's set.
  Recovered(
    /// The ticket.
    ticket: String,
    /// The assignment.
    seq: Int,
  )

  /// The host ran the project's check at a commit, or could not. The record
  /// is what a passing check's entry id names, so the proof in the engine's
  /// event points at a line that says what ran and what it printed.
  CheckRecorded(
    /// The ticket.
    ticket: String,
    /// The commit the check ran against.
    commit: String,
    /// The command, as the project's policy gave it.
    command: String,
    /// `passed`, `failed` or `unfinished`.
    outcome: String,
    /// The bounded tail of what the check printed, or why it did not finish.
    detail: String,
    /// When the check ran, in milliseconds since the epoch. Zero in a record
    /// written before the time was kept, which a client reads as unknown.
    at_ms: Int,
  )

  /// What a source's last pass left for a person to read: a rate limit's end,
  /// an answer GitHub gave that could not be read, items skipped. The host
  /// writes one only when the words change, so a source that stays broken for
  /// a day adds one line and not one for every poll.
  SourceNote(
    /// The source's name.
    source: String,
    /// The words, capped. Empty when the source recovered.
    text: String,
  )

  /// Jev was tried for a trigger and the model router decided it instead, or
  /// the pass never reached it. Evaluation counts these to see how often the
  /// fallback runs and why, and the board shows the reason beside the trigger.
  JevFallback(
    /// The trigger.
    trigger: String,
    /// The reason, as `project/jev.why_word` spells it.
    why: String,
  )

  /// Somebody left an emoji on a message, or took it back
  /// (protocol-change/152).
  Reacted(
    /// The message.
    target: project_reactions.Target,
    /// Who: `owner`, `router`, or a ticket's id for its worker.
    actor: String,
    /// The emoji.
    emoji: String,
    /// Whether the mark was added or taken back.
    change: project_reactions.Change,
  )

  /// The marker a compaction writes about itself, so that the event it
  /// compacts to is never the engine's newest and the ledger's numbering
  /// continues past the point. It changes no table.
  Retention(
    /// How many triggers the compaction dropped.
    dropped: Int,
  )

  /// An assignment's worktree was kept when its ticket ended, because it held
  /// commits its base lacks. The board names it from this record.
  TreeKept(
    /// The ticket.
    ticket: String,
    /// The assignment.
    seq: Int,
    /// Where the worktree is.
    path: String,
    /// Why it stayed.
    reason: String,
  )

  /// The owner had a ticket's commit put on a branch of their own repository.
  /// The board says where the work went from this record.
  Landed(
    /// The ticket.
    ticket: String,
    /// The commit the branch was put at.
    commit: String,
    /// The branch, without `refs/heads/`.
    branch: String,
    /// Who asked, the owner's principal.
    by: String,
    /// When, in milliseconds since the epoch.
    at_ms: Int,
  )

  /// A build of the project's template finished at a commit. The record is
  /// what makes the template ready again after a restart, with the digest of
  /// the commands that built it so that a changed command builds again.
  TemplateBuilt(
    /// The base commit the template was built at.
    commit: String,
    /// The digest of the `setup` and `check` commands.
    digest: String,
  )

  /// A build of the project's template failed. The record is what the board
  /// shows after a restart, and what a rebuild that failed keeps beside the
  /// last good template.
  TemplateFailed(
    /// The step that failed: `cutting`, `setup` or `base_check`.
    stage: String,
    /// The end of what the step printed, or why it could not run.
    output: String,
  )

  /// The owner changed one of the project's own settings. The record is the
  /// settings' whole history: replay folds them in order, so the values in
  /// force after a restart are the ones before it, and each says who changed
  /// what and when. Compaction keeps every one.
  SettingChanged(
    /// The key, as `project_overrides.key_word` spells it.
    key: String,
    /// The words of the new value, or none when the project gave the key back
    /// to the `[project]` table.
    values: Option(List(String)),
    /// Who changed it, the owner's principal.
    by: String,
    /// When, in milliseconds since the epoch.
    at_ms: Int,
  )

  /// The router kept a note, which rests on a post of the owner's
  /// (`client/project_notebook`).
  NoteKept(
    /// The note's id.
    id: String,
    /// The router's words.
    text: String,
    /// The post.
    post: String,
    /// What the owner wrote there, cut to a bound. It is kept beside the note
    /// because the post's own text goes with the post after thirty days.
    said: String,
    /// When, in milliseconds since the epoch.
    at_ms: Int,
  )

  /// The router kept what somebody other than the owner said
  /// (protocol-change/175). It is a record of its own, so that a build that
  /// knows only the owner's notes refuses the ledger and never reads this one as
  /// the owner's.
  NoteHeard(
    /// The note's id.
    id: String,
    /// The router's words.
    text: String,
    /// The message.
    post: String,
    /// Who sent it, as the source names them.
    from: String,
    /// What they wrote, cut to a bound.
    said: String,
    /// When, in milliseconds since the epoch.
    at_ms: Int,
  )

  /// A note was dropped.
  NoteDropped(
    /// The note.
    id: String,
    /// `router`, or the owner's principal.
    by: String,
  )

  /// The router proposed a value for one of the project's settings. It changes
  /// nothing until the owner approves it.
  SettingProposed(
    /// The proposal's id.
    id: String,
    /// The key, as `project_overrides.key_word` spells it.
    key: String,
    /// The words of the proposed value.
    values: List(String),
    /// The router's reason.
    reason: String,
    /// When, in milliseconds since the epoch.
    at_ms: Int,
  )

  /// The owner decided about a proposal. An approved value has a
  /// `SettingChanged` line of its own before this one.
  ProposalSettled(
    /// The proposal.
    id: String,
    /// What they decided.
    ruling: ProposalRuling,
    /// The owner's principal.
    by: String,
    /// When, in milliseconds since the epoch.
    at_ms: Int,
  )
}

/// What the actor does for one effect.
pub type Job {
  /// Create or recover the worker session under `key` and bind it.
  StartJob(
    /// The ticket.
    ticket: String,
    /// The assignment.
    seq: Int,
    /// The idempotency key.
    key: String,
  )

  /// Hand a stored trigger to the assignment's worker.
  DeliverJob(
    /// The ticket.
    ticket: String,
    /// The assignment.
    seq: Int,
    /// The trigger.
    trigger: String,
  )

  /// Show the router these candidates.
  OfferJob(
    /// The candidates in order.
    triggers: List(String),
  )

  /// Wake the router with tickets that came to rest.
  TellJob(
    /// The tickets.
    tickets: List(String),
  )

  /// Read the head of the idle worker's branch and report it.
  ObserveJob(
    /// The ticket.
    ticket: String,
    /// The assignment whose worktree to read.
    seq: Int,
  )

  /// Run the project's check at a commit.
  CheckJob(
    /// The ticket.
    ticket: String,
    /// The commit to check.
    commit: String,
  )

  /// Push the ticket's branch at a commit and open its pull request.
  PublishJob(
    /// The ticket.
    ticket: String,
    /// The commit to publish.
    commit: String,
  )

  /// End the assignment's session.
  StopJob(
    /// The ticket.
    ticket: String,
    /// The assignment.
    seq: Int,
  )

  /// Tell a worker that a restart interrupted its assignment. The note goes
  /// through the worker's endpoint, which opens the saved session first, so the
  /// row is also what brings a worker back when the open must wait.
  RecoverJob(
    /// The ticket.
    ticket: String,
    /// The assignment.
    seq: Int,
  )

  /// Open a saved session of the project, trying again under the usual
  /// back-off while it refuses. The router is the one it is queued for.
  ReopenJob(
    /// The session.
    session: String,
  )

  /// Build the project's template, or look at whether the base moved and build
  /// it again if so. One row at a time stands for it, keyed `build`.
  TemplateJob

  /// Post a router's reply to a GitHub issue or pull request as a comment.
  ReplyJob(
    /// The trigger the reply answers.
    subject: String,
    /// The issue or pull request number, from the subject's thread.
    number: Int,
    /// The purpose word, which sets the word cap.
    purpose: String,
    /// The router's words, before they are made safe for GitHub.
    text: String,
    /// The reply's own key, which names its marker comment.
    key: String,
    /// When the reply was queued, so a search for its marker starts there.
    queued_ms: Int,
  )
}

/// A time no due scan reaches, for rows the host keeps for reading and never
/// performs.
pub const never_ms = 9_000_000_000_000_000

/// Writes an engine event as a ledger line.
///
/// ## Examples
///
/// ```gleam
/// assert project_records.decode_line(project_records.encode_event(event.RouterTurnEnded))
///   == Ok(project_records.Engine(event.RouterTurnEnded))
/// ```
pub fn encode_event(incoming: Event) -> String {
  codec.encode(incoming)
}

/// Writes a host record as a ledger line.
///
/// ## Examples
///
/// ```gleam
/// let line = project_records.encode_record(project_records.HandedBack("t", "c", "r"))
/// assert project_records.decode_line(line)
///   == Ok(project_records.Host(project_records.HandedBack("t", "c", "r")))
/// ```
pub fn encode_record(record: Record) -> String {
  record_json(record) |> json.to_string
}

/// The ledger line of a host record. The `host` field names the variant, and
/// is also what `decode_line` uses to tell a host record from an engine event.
fn record_json(record: Record) -> Json {
  // Each variant writes every field that `host_decoder` reads back.
  case record {
    TriggerText(trigger:, source:, actor:, body:) ->
      json.object([
        #("host", json.string("text")),
        #("trigger", json.string(trigger)),
        #("source", json.string(source)),
        #("actor", json.string(actor)),
        #("body", json.string(body)),
      ])
    QuestionText(ticket:, question:, body:) ->
      json.object([
        #("host", json.string("question")),
        #("ticket", json.string(ticket)),
        #("question", json.int(question)),
        #("body", json.string(body)),
      ])
    ReplyQueued(subject:, purpose:, body:) ->
      json.object([
        #("host", json.string("reply")),
        #("subject", json.string(subject)),
        #("purpose", json.string(purpose)),
        #("body", json.string(body)),
      ])
    RelayReplySettled(key:, ruling:, by:) ->
      json.object([
        #("host", json.string("relay_reply")),
        #("key", json.string(key)),
        #("ruling", json.string(ruling_word(ruling))),
        #("by", json.string(by)),
      ])
    RelayRead(source:, seq:, place:) ->
      json.object([
        #("host", json.string("relay_read")),
        #("source", json.string(source)),
        #("seq", json.int(seq)),
        #("place", json.int(place)),
      ])
    StartWritten(source:, post:) -> {
      let #(kind, to) = project_starts.kind_words(post.kind)
      json.object([
        #("host", json.string("start")),
        #("source", json.string(source)),
        #("id", json.string(post.id)),
        #("kind", json.string(kind)),
        #("to", json.nullable(to, json.string)),
        #("title", json.string(post.title)),
        #("text", json.string(post.text)),
        #("about", json.nullable(post.about, json.string)),
        ..project_starts.plan_fields(post.kind)
      ])
    }
    StartMoved(source:, post:, outcome:, by:) -> {
      let #(word, reason) = project_starts.outcome_words(outcome)
      json.object([
        #("host", json.string("start_moved")),
        #("source", json.string(source)),
        #("id", json.string(post)),
        #("outcome", json.string(word)),
        #("reason", json.nullable(reason, json.string)),
        #("by", json.nullable(by, json.string)),
      ])
    }
    StartHeard(post:, trigger:) ->
      json.object([
        #("host", json.string("start_heard")),
        #("id", json.string(post)),
        #("trigger", json.string(trigger)),
      ])
    StartsTold(posts:) ->
      json.object([
        #("host", json.string("starts_told")),
        #("ids", json.array(posts, json.string)),
      ])
    OwnerTold(id:, body:, ticket:, intent:, options:, recommended:) ->
      json.object([
        #("host", json.string("told")),
        #("id", json.string(id)),
        #("body", json.string(body)),
        #("ticket", json.nullable(ticket, json.string)),
        #("asks", json.bool(intent == event.Asks)),
        #("options", json.array(options, json.string)),
        #("recommended", json.nullable(recommended, json.int)),
      ])
    ReminderSet(id:, text:, due_ms:, every_ms:, until_ms:, by:) ->
      json.object([
        #("host", json.string("reminder")),
        #("id", json.string(id)),
        #("text", json.string(text)),
        #("due_ms", json.int(due_ms)),
        #("every_ms", json.nullable(every_ms, json.int)),
        #("until_ms", json.int(until_ms)),
        #("by", json.string(by)),
      ])
    ReminderFired(id:, at_ms:) ->
      json.object([
        #("host", json.string("reminder_fired")),
        #("id", json.string(id)),
        #("at_ms", json.int(at_ms)),
      ])
    ReminderDropped(id:) ->
      json.object([
        #("host", json.string("reminder_dropped")),
        #("id", json.string(id)),
      ])
    RoutineProposed(id:, program:, by:, at_ms:) ->
      json.object([
        #("host", json.string("routine")),
        #("id", json.string(id)),
        #("program", project_routines.encode_program(program)),
        #("by", json.string(by)),
        #("at_ms", json.int(at_ms)),
      ])
    RoutineApproved(id:, by:, at_ms:) ->
      json.object([
        #("host", json.string("routine_approved")),
        #("id", json.string(id)),
        #("by", json.string(by)),
        #("at_ms", json.int(at_ms)),
      ])
    RoutineDropped(id:, by:) ->
      json.object([
        #("host", json.string("routine_dropped")),
        #("id", json.string(id)),
        #("by", json.string(by)),
      ])
    RoutineStarted(id:, at_ms:) ->
      json.object([
        #("host", json.string("routine_started")),
        #("id", json.string(id)),
        #("at_ms", json.int(at_ms)),
      ])
    RoutineEnded(id:, run:, at_ms:, outcome:) ->
      json.object([
        #("host", json.string("routine_ended")),
        #("id", json.string(id)),
        #("run", json.int(run)),
        #("at_ms", json.int(at_ms)),
        ..project_routines.outcome_fields(outcome)
      ])
    RoutineTold(id:) ->
      json.object([
        #("host", json.string("routine_told")),
        #("id", json.string(id)),
      ])
    LookupSeen(name:, digest:, text:) ->
      json.object([
        #("host", json.string("lookup_seen")),
        #("name", json.string(name)),
        #("digest", json.string(digest)),
        #("text", json.string(text)),
      ])
    LookupAccepted(name:, digest:, by:, at_ms:) ->
      json.object([
        #("host", json.string("lookup_accepted")),
        #("name", json.string(name)),
        #("digest", json.string(digest)),
        #("by", json.string(by)),
        #("at_ms", json.int(at_ms)),
      ])
    KeptHere(ticket:) ->
      json.object([
        #("host", json.string("kept_here")),
        #("ticket", json.string(ticket)),
      ])
    HandedBack(ticket:, trigger:, reason:) ->
      json.object([
        #("host", json.string("handback")),
        #("ticket", json.string(ticket)),
        #("trigger", json.string(trigger)),
        #("reason", json.string(reason)),
      ])
    Recovered(ticket:, seq:) ->
      json.object([
        #("host", json.string("recovered")),
        #("ticket", json.string(ticket)),
        #("seq", json.int(seq)),
      ])
    CheckRecorded(ticket:, commit:, command:, outcome:, detail:, at_ms:) ->
      json.object([
        #("host", json.string("check")),
        #("ticket", json.string(ticket)),
        #("commit", json.string(commit)),
        #("command", json.string(command)),
        #("outcome", json.string(outcome)),
        #("detail", json.string(detail)),
        #("at_ms", json.int(at_ms)),
      ])
    JevFallback(trigger:, why:) ->
      json.object([
        #("host", json.string("jev_fallback")),
        #("trigger", json.string(trigger)),
        #("why", json.string(why)),
      ])
    Reacted(target:, actor:, emoji:, change:) ->
      json.object([
        #("host", json.string("reacted")),
        #("target", json.string(project_reactions.target_word(target))),
        #("actor", json.string(actor)),
        #("emoji", json.string(emoji)),
        #(
          "added",
          json.bool(case change {
            project_reactions.Add -> True
            project_reactions.Remove -> False
          }),
        ),
      ])
    Retention(dropped:) ->
      json.object([
        #("host", json.string("retention")),
        #("dropped", json.int(dropped)),
      ])
    SourceNote(source:, text:) ->
      json.object([
        #("host", json.string("source_note")),
        #("source", json.string(source)),
        #("text", json.string(text)),
      ])
    TreeKept(ticket:, seq:, path:, reason:) ->
      json.object([
        #("host", json.string("tree_kept")),
        #("ticket", json.string(ticket)),
        #("seq", json.int(seq)),
        #("path", json.string(path)),
        #("reason", json.string(reason)),
      ])
    Landed(ticket:, commit:, branch:, by:, at_ms:) ->
      json.object([
        #("host", json.string("landed")),
        #("ticket", json.string(ticket)),
        #("commit", json.string(commit)),
        #("branch", json.string(branch)),
        #("by", json.string(by)),
        #("at_ms", json.int(at_ms)),
      ])
    TemplateBuilt(commit:, digest:) ->
      json.object([
        #("host", json.string("template_built")),
        #("commit", json.string(commit)),
        #("digest", json.string(digest)),
      ])
    TemplateFailed(stage:, output:) ->
      json.object([
        #("host", json.string("template_failed")),
        #("stage", json.string(stage)),
        #("output", json.string(output)),
      ])
    SettingChanged(key:, values:, by:, at_ms:) ->
      json.object([
        #("host", json.string("setting")),
        #("key", json.string(key)),
        #("values", json.nullable(values, json.array(_, json.string))),
        #("by", json.string(by)),
        #("at_ms", json.int(at_ms)),
      ])
    NoteKept(id:, text:, post:, said:, at_ms:) ->
      json.object([
        #("host", json.string("note")),
        #("id", json.string(id)),
        #("text", json.string(text)),
        #("post", json.string(post)),
        #("said", json.string(said)),
        #("at_ms", json.int(at_ms)),
      ])
    NoteHeard(id:, text:, post:, from:, said:, at_ms:) ->
      json.object([
        #("host", json.string("note_heard")),
        #("id", json.string(id)),
        #("text", json.string(text)),
        #("post", json.string(post)),
        #("from", json.string(from)),
        #("said", json.string(said)),
        #("at_ms", json.int(at_ms)),
      ])
    NoteDropped(id:, by:) ->
      json.object([
        #("host", json.string("note_dropped")),
        #("id", json.string(id)),
        #("by", json.string(by)),
      ])
    SettingProposed(id:, key:, values:, reason:, at_ms:) ->
      json.object([
        #("host", json.string("proposed")),
        #("id", json.string(id)),
        #("key", json.string(key)),
        #("values", json.array(values, json.string)),
        #("reason", json.string(reason)),
        #("at_ms", json.int(at_ms)),
      ])
    ProposalSettled(id:, ruling:, by:, at_ms:) ->
      json.object([
        #("host", json.string("proposal_settled")),
        #("id", json.string(id)),
        #("approved", json.bool(ruling == Approve)),
        #("by", json.string(by)),
        #("at_ms", json.int(at_ms)),
      ])
  }
}

/// Reads a ledger line. A line with a `host` field is a host record and any
/// other line must be an engine event; text that is neither is an error, and
/// the caller refuses to start on it.
///
/// ## Examples
///
/// ```gleam
/// assert project_records.decode_line("nonsense") == Error("not a ledger line")
/// ```
pub fn decode_line(text: String) -> Result(Line, String) {
  case json.parse(text, host_decoder()) {
    Ok(record) -> Ok(Host(record))
    Error(_) ->
      case codec.decode(text) {
        Ok(found) -> Ok(Engine(found))
        Error(codec.Malformed) -> Error("not a ledger line")
      }
  }
}

/// A message's intent from whether it asks something, as it is written.
///
/// ## Examples
///
/// ```gleam
/// assert project_records.intent_of(True) == event.Asks
/// ```
pub fn intent_of(asks: Bool) -> event.Intent {
  case asks {
    True -> event.Asks
    False -> event.Tells
  }
}

/// The word a ruling is written and logged as.
///
/// ## Examples
///
/// ```gleam
/// assert project_records.ruling_word(project_records.SendReply) == "send"
/// ```
pub fn ruling_word(ruling: ReplyRuling) -> String {
  case ruling {
    SendReply -> "send"
    DiscardReply -> "discard"
  }
}

/// Decodes the word `ruling_word` writes.
fn ruling_decoder() -> decode.Decoder(ReplyRuling) {
  use word <- decode.then(decode.string)

  // A word that is neither fails the line. Reading it as either would post a
  // text the owner dropped, or drop one they sent.
  case word {
    "send" -> decode.success(SendReply)
    "discard" -> decode.success(DiscardReply)
    _ -> decode.failure(DiscardReply, "a ruling on a reply")
  }
}

/// Decodes a host record by its `host` word. A word it does not know fails the
/// decoder, which `decode_line` then reads as an engine event.
fn host_decoder() -> decode.Decoder(Record) {
  use kind <- decode.field("host", decode.string)

  // Each arm reads the fields its variant wrote in `record_json`.
  case kind {
    "text" -> {
      use trigger <- decode.field("trigger", decode.string)
      use source <- decode.field("source", decode.string)
      use actor <- decode.field("actor", decode.string)
      use body <- decode.field("body", decode.string)
      decode.success(TriggerText(trigger:, source:, actor:, body:))
    }
    "question" -> {
      use ticket <- decode.field("ticket", decode.string)
      use question <- decode.field("question", decode.int)
      use body <- decode.field("body", decode.string)
      decode.success(QuestionText(ticket:, question:, body:))
    }
    "reply" -> {
      use subject <- decode.field("subject", decode.string)
      use purpose <- decode.field("purpose", decode.string)
      use body <- decode.field("body", decode.string)
      decode.success(ReplyQueued(subject:, purpose:, body:))
    }
    "relay_reply" -> {
      use key <- decode.field("key", decode.string)
      use ruling <- decode.field("ruling", ruling_decoder())
      use by <- decode.field("by", decode.string)
      decode.success(RelayReplySettled(key:, ruling:, by:))
    }
    "relay_read" -> {
      use source <- decode.field("source", decode.string)
      use seq <- decode.field("seq", decode.int)
      use place <- decode.field("place", decode.int)
      decode.success(RelayRead(source:, seq:, place:))
    }
    "start" -> {
      use source <- decode.field("source", decode.string)
      use id <- decode.field("id", decode.string)
      use kind <- decode.then(project_starts.kind_decoder("kind"))
      use title <- decode.field("title", decode.string)
      use text <- decode.field("text", decode.string)
      use about <- decode.field("about", decode.optional(decode.string))
      decode.success(StartWritten(
        source:,
        post: project_starts.Post(id:, kind:, title:, text:, about:),
      ))
    }
    "start_moved" -> {
      use source <- decode.field("source", decode.string)
      use post <- decode.field("id", decode.string)
      use outcome <- decode.then(project_starts.outcome_decoder())
      use by <- decode.field("by", decode.optional(decode.string))
      decode.success(StartMoved(source:, post:, outcome:, by:))
    }
    "start_heard" -> {
      use post <- decode.field("id", decode.string)
      use trigger <- decode.field("trigger", decode.string)
      decode.success(StartHeard(post:, trigger:))
    }
    "starts_told" -> {
      use posts <- decode.field("ids", decode.list(decode.string))
      decode.success(StartsTold(posts:))
    }
    "told" -> {
      use id <- decode.field("id", decode.string)
      use body <- decode.field("body", decode.string)
      use ticket <- decode.field("ticket", decode.optional(decode.string))
      use intent <- decode.field("asks", decode.map(decode.bool, intent_of))
      use options <- decode.field("options", decode.list(decode.string))

      // A line written before there was a recommendation has none.
      use recommended <- decode.optional_field(
        "recommended",
        None,
        decode.optional(decode.int),
      )
      decode.success(OwnerTold(
        id:,
        body:,
        ticket:,
        intent:,
        options:,
        recommended:,
      ))
    }
    "reminder" -> {
      use id <- decode.field("id", decode.string)
      use text <- decode.field("text", decode.string)
      use due_ms <- decode.field("due_ms", decode.int)
      use every_ms <- decode.field("every_ms", decode.optional(decode.int))
      use until_ms <- decode.field("until_ms", decode.int)

      // Before the owner could set one, every reminder was the router's.
      use by <- decode.optional_field("by", "router", decode.string)
      decode.success(ReminderSet(id:, text:, due_ms:, every_ms:, until_ms:, by:))
    }
    "reminder_fired" -> {
      use id <- decode.field("id", decode.string)
      use at_ms <- decode.field("at_ms", decode.int)
      decode.success(ReminderFired(id:, at_ms:))
    }
    "reminder_dropped" -> {
      use id <- decode.field("id", decode.string)
      decode.success(ReminderDropped(id:))
    }
    "routine" -> {
      use id <- decode.field("id", decode.string)
      use program <- decode.field("program", project_routines.program_decoder())
      use by <- decode.field("by", decode.string)
      use at_ms <- decode.field("at_ms", decode.int)
      decode.success(RoutineProposed(id:, program:, by:, at_ms:))
    }
    "routine_approved" -> {
      use id <- decode.field("id", decode.string)
      use by <- decode.field("by", decode.string)
      use at_ms <- decode.field("at_ms", decode.int)
      decode.success(RoutineApproved(id:, by:, at_ms:))
    }
    "routine_dropped" -> {
      use id <- decode.field("id", decode.string)
      use by <- decode.field("by", decode.string)
      decode.success(RoutineDropped(id:, by:))
    }
    "routine_started" -> {
      use id <- decode.field("id", decode.string)
      use at_ms <- decode.field("at_ms", decode.int)
      decode.success(RoutineStarted(id:, at_ms:))
    }
    "routine_ended" -> {
      use id <- decode.field("id", decode.string)
      use run <- decode.field("run", decode.int)
      use at_ms <- decode.field("at_ms", decode.int)
      use outcome <- decode.then(project_routines.outcome_decoder())
      decode.success(RoutineEnded(id:, run:, at_ms:, outcome:))
    }
    "routine_told" -> {
      use id <- decode.field("id", decode.string)
      decode.success(RoutineTold(id:))
    }
    "lookup_seen" -> {
      use name <- decode.field("name", decode.string)
      use digest <- decode.field("digest", decode.string)
      use text <- decode.field("text", decode.string)
      decode.success(LookupSeen(name:, digest:, text:))
    }
    "lookup_accepted" -> {
      use name <- decode.field("name", decode.string)
      use digest <- decode.field("digest", decode.string)
      use by <- decode.field("by", decode.string)
      use at_ms <- decode.field("at_ms", decode.int)
      decode.success(LookupAccepted(name:, digest:, by:, at_ms:))
    }
    "kept_here" -> {
      use ticket <- decode.field("ticket", decode.string)
      decode.success(KeptHere(ticket:))
    }
    "handback" -> {
      use ticket <- decode.field("ticket", decode.string)
      use trigger <- decode.field("trigger", decode.string)
      use reason <- decode.field("reason", decode.string)
      decode.success(HandedBack(ticket:, trigger:, reason:))
    }
    "recovered" -> {
      use ticket <- decode.field("ticket", decode.string)
      use seq <- decode.field("seq", decode.int)
      decode.success(Recovered(ticket:, seq:))
    }
    "check" -> {
      use ticket <- decode.field("ticket", decode.string)
      use commit <- decode.field("commit", decode.string)
      use command <- decode.field("command", decode.string)
      use outcome <- decode.field("outcome", decode.string)
      use detail <- decode.field("detail", decode.string)
      use at_ms <- decode.optional_field("at_ms", 0, decode.int)
      decode.success(CheckRecorded(
        ticket:,
        commit:,
        command:,
        outcome:,
        detail:,
        at_ms:,
      ))
    }
    "jev_fallback" -> {
      use trigger <- decode.field("trigger", decode.string)
      use why <- decode.field("why", decode.string)
      decode.success(JevFallback(trigger:, why:))
    }
    "reacted" -> {
      use target <- decode.field("target", target_decoder())
      use actor <- decode.field("actor", decode.string)
      use emoji <- decode.field("emoji", decode.string)
      use change <- decode.field("added", decode.map(decode.bool, change_of))
      decode.success(Reacted(target:, actor:, emoji:, change:))
    }
    "retention" -> {
      use dropped <- decode.field("dropped", decode.int)
      decode.success(Retention(dropped:))
    }
    "source_note" -> {
      use source <- decode.field("source", decode.string)
      use text <- decode.field("text", decode.string)
      decode.success(SourceNote(source:, text:))
    }
    "tree_kept" -> {
      use ticket <- decode.field("ticket", decode.string)
      use seq <- decode.field("seq", decode.int)
      use path <- decode.field("path", decode.string)
      use reason <- decode.field("reason", decode.string)
      decode.success(TreeKept(ticket:, seq:, path:, reason:))
    }
    "landed" -> {
      use ticket <- decode.field("ticket", decode.string)
      use commit <- decode.field("commit", decode.string)
      use branch <- decode.field("branch", decode.string)
      use by <- decode.field("by", decode.string)
      use at_ms <- decode.field("at_ms", decode.int)
      decode.success(Landed(ticket:, commit:, branch:, by:, at_ms:))
    }
    "template_built" -> {
      use commit <- decode.field("commit", decode.string)
      use digest <- decode.field("digest", decode.string)
      decode.success(TemplateBuilt(commit:, digest:))
    }
    "template_failed" -> {
      use stage <- decode.field("stage", decode.string)
      use output <- decode.field("output", decode.string)
      decode.success(TemplateFailed(stage:, output:))
    }
    "setting" -> {
      use key <- decode.field("key", decode.string)
      use values <- decode.field(
        "values",
        decode.optional(decode.list(decode.string)),
      )
      use by <- decode.field("by", decode.string)
      use at_ms <- decode.field("at_ms", decode.int)
      decode.success(SettingChanged(key:, values:, by:, at_ms:))
    }
    "note" -> {
      use id <- decode.field("id", decode.string)
      use text <- decode.field("text", decode.string)
      use post <- decode.field("post", decode.string)
      use said <- decode.field("said", decode.string)
      use at_ms <- decode.field("at_ms", decode.int)
      decode.success(NoteKept(id:, text:, post:, said:, at_ms:))
    }
    "note_heard" -> {
      use id <- decode.field("id", decode.string)
      use text <- decode.field("text", decode.string)
      use post <- decode.field("post", decode.string)
      use from <- decode.field("from", decode.string)
      use said <- decode.field("said", decode.string)
      use at_ms <- decode.field("at_ms", decode.int)
      decode.success(NoteHeard(id:, text:, post:, from:, said:, at_ms:))
    }
    "note_dropped" -> {
      use id <- decode.field("id", decode.string)
      use by <- decode.field("by", decode.string)
      decode.success(NoteDropped(id:, by:))
    }
    "proposed" -> {
      use id <- decode.field("id", decode.string)
      use key <- decode.field("key", decode.string)
      use values <- decode.field("values", decode.list(decode.string))
      use reason <- decode.field("reason", decode.string)
      use at_ms <- decode.field("at_ms", decode.int)
      decode.success(SettingProposed(id:, key:, values:, reason:, at_ms:))
    }
    "proposal_settled" -> {
      use id <- decode.field("id", decode.string)
      use ruling <- decode.field("approved", decode.map(decode.bool, ruling_of))
      use by <- decode.field("by", decode.string)
      use at_ms <- decode.field("at_ms", decode.int)
      decode.success(ProposalSettled(id:, ruling:, by:, at_ms:))
    }
    _ -> decode.failure(HandedBack("", "", ""), "a known host record")
  }
}

/// The change a stored `added` stands for.
fn change_of(added: Bool) -> project_reactions.Change {
  case added {
    True -> project_reactions.Add
    False -> project_reactions.Remove
  }
}

/// A target word, refused when it names no message.
fn target_decoder() -> decode.Decoder(project_reactions.Target) {
  use word <- decode.then(decode.string)

  // A word that is not a target is a corrupt line, not a mark on nothing.
  case project_reactions.parse_target(word) {
    Ok(target) -> decode.success(target)
    Error(Nil) -> decode.failure(project_reactions.Line(1), "a reaction target")
  }
}

/// The ruling a stored `approved` stands for.
fn ruling_of(approved: Bool) -> ProposalRuling {
  case approved {
    True -> Approve
    False -> Decline
  }
}

// --- effects as jobs ---------------------------------------------------------

/// The ledger row an effect becomes, keyed by the event that caused it. The
/// event's sequence number joins the key of effects that no other fact names,
/// so a repeat of the same event writes the same row.
///
/// ## Examples
///
/// ```gleam
/// // project_records.draft(7, 1_700_000_000_000, event.OfferCandidates([]))
/// ```
pub fn draft(
  seq: Int,
  now_ms: Int,
  effect: Effect,
) -> project_ledger.EffectDraft {
  // The key of each row is built from the ids that make the effect unique, so
  // a repeat of the same event cannot queue a second copy of the same work.
  case effect {
    event.StartSession(ticket:, seq: assignment, key:, mandate:) -> {
      let recorded = policy.for_mandate(mandate)
      row(
        "start",
        key,
        [
          #("ticket", json.string(ticket.value)),
          #("seq", json.int(assignment)),
          #("key", json.string(key)),
          #("policy", json.string(policy_text(recorded))),
        ],
        now_ms,
      )
    }
    event.Deliver(ticket:, seq: assignment, trigger:) ->
      row(
        "deliver",
        ticket.value <> ":" <> int.to_string(assignment) <> ":" <> trigger.value,
        [
          #("ticket", json.string(ticket.value)),
          #("seq", json.int(assignment)),
          #("trigger", json.string(trigger.value)),
        ],
        now_ms,
      )
    event.OfferCandidates(triggers:) ->
      row(
        "offer",
        int.to_string(seq),
        [
          #(
            "triggers",
            json.array(triggers, fn(each) { json.string(each.value) }),
          ),
        ],
        now_ms,
      )
    event.TellRouter(tickets:) ->
      row(
        "tell",
        int.to_string(seq),
        [
          #(
            "tickets",
            json.array(tickets, fn(each) { json.string(each.value) }),
          ),
        ],
        now_ms,
      )
    event.ObserveHead(ticket:, seq: assignment) ->
      row(
        "observe",
        ticket.value
          <> ":"
          <> int.to_string(assignment)
          <> ":"
          <> int.to_string(seq),
        [
          #("ticket", json.string(ticket.value)),
          #("seq", json.int(assignment)),
        ],
        now_ms,
      )
    event.RequestCheck(ticket:, commit:) ->
      row(
        "check",
        ticket.value <> ":" <> commit.value <> ":" <> int.to_string(seq),
        [
          #("ticket", json.string(ticket.value)),
          #("commit", json.string(commit.value)),
        ],
        now_ms,
      )
    event.PublishBranch(ticket:, branch: _, commit:) ->
      row(
        "publish",
        ticket.value <> ":" <> commit.value <> ":" <> int.to_string(seq),
        [
          #("ticket", json.string(ticket.value)),
          #("commit", json.string(commit.value)),
        ],
        now_ms,
      )
    event.StopSession(ticket:, seq: assignment) ->
      row(
        "stop",
        ticket.value <> ":" <> int.to_string(assignment),
        [
          #("ticket", json.string(ticket.value)),
          #("seq", json.int(assignment)),
        ],
        now_ms,
      )
  }
}

/// The row that builds the project's template, or looks at whether the base
/// moved, due at `due_ms`. There is one key, so a project holds at most one such
/// row, and a restart, a tick and a person's retry all ask for the same build.
///
/// ## Examples
///
/// ```gleam
/// assert project_records.template_draft(5).key == "build"
/// ```
pub fn template_draft(due_ms: Int) -> project_ledger.EffectDraft {
  row("template", "build", [], due_ms)
}

/// The row that tells a worker its assignment was interrupted by a restart,
/// due at once. The key is the assignment, so the row is one per assignment.
///
/// ## Examples
///
/// ```gleam
/// assert project_records.recovery_draft("t-a", 1, 0).key == "t-a:1"
/// ```
pub fn recovery_draft(
  ticket: String,
  seq: Int,
  now_ms: Int,
) -> project_ledger.EffectDraft {
  row(
    "recover",
    ticket <> ":" <> int.to_string(seq),
    [#("ticket", json.string(ticket)), #("seq", json.int(seq))],
    now_ms,
  )
}

/// The row that opens a saved session of the project, due at `due_ms`. The key
/// is the session, so a project holds at most one such row per session and a
/// restart queues no second.
///
/// ## Examples
///
/// ```gleam
/// assert project_records.reopen_draft("0198", 5).key == "0198"
/// ```
pub fn reopen_draft(
  session: String,
  due_ms: Int,
) -> project_ledger.EffectDraft {
  row("reopen", session, [#("session", json.string(session))], due_ms)
}

/// The row that posts a router's reply to GitHub, due at once. Its key leads
/// with the ledger position in twelve digits, so the rows of one thread sort
/// in the order the replies were queued, and the performer posts them in that
/// order.
///
/// ## Examples
///
/// ```gleam
/// assert project_records.github_reply_draft(7, "gh-c-1", 12, "clarify", "which one?", 0).key
///   == "000000000007:gh-c-1"
/// ```
pub fn github_reply_draft(
  seq: Int,
  subject: String,
  number: Int,
  purpose: String,
  text: String,
  now_ms: Int,
) -> project_ledger.EffectDraft {
  let key = string.pad_start(int.to_string(seq), 12, "0") <> ":" <> subject
  row(
    "github_reply",
    key,
    [
      #("subject", json.string(subject)),
      #("number", json.int(number)),
      #("purpose", json.string(purpose)),
      #("text", json.string(text)),
      #("key", json.string(key)),
      #("queued_ms", json.int(now_ms)),
    ],
    now_ms,
  )
}

/// An effect row due at `now_ms`, with its fields as a JSON object payload.
fn row(
  kind: String,
  key: String,
  fields: List(#(String, Json)),
  now_ms: Int,
) -> project_ledger.EffectDraft {
  project_ledger.EffectDraft(
    kind:,
    key:,
    payload_json: json.to_string(json.object(fields)),
    due_ms: now_ms,
  )
}

/// The policy the Mandate derived, recorded with the start so a reader of the
/// ledger sees what the worker was meant to get. Enforcement by the broker is a
/// later slice; this slice records the result and does not apply it.
fn policy_text(found: policy.WorkerPolicy) -> String {
  // The network posture as a word.
  let network = case found.network {
    policy.RegistriesOnly -> "registries_only"
    policy.OwnerSessionPolicy -> "owner_session_policy"
  }

  // The approvals posture as a word.
  let approvals = case found.approvals {
    policy.ApprovalsRefused -> "refused"
    policy.ApprovalsToPerson -> "to_person"
  }

  "network=" <> network <> " credentials=none approvals=" <> approvals
}

/// Reads a queued row back into the job it stands for.
///
/// ## Examples
///
/// ```gleam
/// assert project_records.job(project_ledger.Effect("nonsense", "k", "{}", 0, 0))
///   == Error("unknown job kind nonsense")
/// ```
pub fn job(found: project_ledger.Effect) -> Result(Job, String) {
  let payload = found.payload_json

  // The kind word is the one `draft` wrote. An unknown kind is an error the
  // caller settles, since it can never decode later.
  case found.kind {
    "start" ->
      parse(payload, {
        use ticket <- decode.field("ticket", decode.string)
        use seq <- decode.field("seq", decode.int)
        use key <- decode.field("key", decode.string)
        decode.success(StartJob(ticket:, seq:, key:))
      })
    "deliver" ->
      parse(payload, {
        use ticket <- decode.field("ticket", decode.string)
        use seq <- decode.field("seq", decode.int)
        use trigger <- decode.field("trigger", decode.string)
        decode.success(DeliverJob(ticket:, seq:, trigger:))
      })
    "offer" ->
      parse(payload, {
        use triggers <- decode.field("triggers", decode.list(decode.string))
        decode.success(OfferJob(triggers:))
      })
    "tell" ->
      parse(payload, {
        use tickets <- decode.field("tickets", decode.list(decode.string))
        decode.success(TellJob(tickets:))
      })
    "observe" ->
      parse(payload, {
        use ticket <- decode.field("ticket", decode.string)
        use seq <- decode.field("seq", decode.int)
        decode.success(ObserveJob(ticket:, seq:))
      })
    "check" ->
      parse(payload, {
        use ticket <- decode.field("ticket", decode.string)
        use commit <- decode.field("commit", decode.string)
        decode.success(CheckJob(ticket:, commit:))
      })
    "publish" ->
      parse(payload, {
        use ticket <- decode.field("ticket", decode.string)
        use commit <- decode.field("commit", decode.string)
        decode.success(PublishJob(ticket:, commit:))
      })
    "stop" ->
      parse(payload, {
        use ticket <- decode.field("ticket", decode.string)
        use seq <- decode.field("seq", decode.int)
        decode.success(StopJob(ticket:, seq:))
      })
    "recover" ->
      parse(payload, {
        use ticket <- decode.field("ticket", decode.string)
        use seq <- decode.field("seq", decode.int)
        decode.success(RecoverJob(ticket:, seq:))
      })
    "reopen" ->
      parse(payload, {
        use session <- decode.field("session", decode.string)
        decode.success(ReopenJob(session:))
      })
    "template" -> Ok(TemplateJob)
    "github_reply" ->
      parse(payload, {
        use subject <- decode.field("subject", decode.string)
        use number <- decode.field("number", decode.int)
        use purpose <- decode.field("purpose", decode.string)
        use text <- decode.field("text", decode.string)
        use key <- decode.field("key", decode.string)
        use queued_ms <- decode.field("queued_ms", decode.int)
        decode.success(ReplyJob(
          subject:,
          number:,
          purpose:,
          text:,
          key:,
          queued_ms:,
        ))
      })
    other -> Error("unknown job kind " <> other)
  }
}

fn parse(payload: String, decoder: decode.Decoder(Job)) -> Result(Job, String) {
  case json.parse(payload, decoder) {
    Ok(found) -> Ok(found)
    Error(_) -> Error("malformed job payload")
  }
}

/// Every job a list of effects stands for, as ledger rows.
///
/// ## Examples
///
/// ```gleam
/// assert project_records.drafts(1, 0, []) == []
/// ```
pub fn drafts(
  seq: Int,
  now_ms: Int,
  effects: List(Effect),
) -> List(project_ledger.EffectDraft) {
  list.map(effects, fn(each) { draft(seq, now_ms, each) })
}
