//// What goes into the engine, what comes out, and why it can refuse.
////
//// An `Event` is a fact the host observed or a command a person issued. The
//// ledger stores events and nothing else, and replaying them rebuilds the
//// engine's state exactly, so every field an event needs is in the event:
//// the source's bot identity rides on `TriggerArrived`, the diff's
//// protected-path verdict rides on `Reported`, and times are values the
//// caller passes in. An `Effect` is a request the actor performs; the engine
//// never performs one. A `Refusal` leaves the state untouched.

import gleam/option.{type Option}
import project/gate
import project/host.{type CheckPassed}
import project/model.{
  type ActorId, type Ceiling, type CommandDigest, type CommitId, type Covers,
  type Head, type Judgement, type Label, type Mandate, type Mode, type Outcome,
  type Pin, type PrincipalId, type PullRequestRef, type Report,
  type ReviewReason, type Routing, type RuleId, type SessionEnd, type SessionId,
  type SourceId, type TicketId, type Trigger, type TriggerId,
  type VerdictOutcome,
}

/// The result of the host's check command.
pub type CheckResult {
  /// The check passed. The proof can only be built by the host's event path.
  CheckOk(
    /// The proof.
    proof: CheckPassed,
  )

  /// The check ran and failed.
  CheckRejected(
    /// The commit it ran against.
    commit: CommitId,
    /// The digest of the command.
    digest: CommandDigest,
    /// Whether the work could have caused the failure, which the host judges
    /// from the exit status and the output.
    cause: model.FailureCause,
  )
}

/// One thing the router wrote to a worker. Its text is the host's record.
pub type Note {
  Note(
    /// The id the host gave it.
    id: TriggerId,
    /// System time in milliseconds when it was written.
    at_ms: Int,
  )
}

/// What the router wants of the owner when it writes to them unasked.
pub type Intent {
  /// To know something.
  Tells

  /// An answer.
  Asks
}

/// A fact or a command.
pub type Event {
  /// A source delivered a trigger. `bot` is the source's own identity, so
  /// the engine can drop the project's own messages.
  TriggerArrived(
    /// The trigger.
    trigger: Trigger,
    /// The source's bot identity.
    bot: ActorId,
  )

  /// The router routed a candidate with `accept`, `attach` or `resume`.
  Routed(
    /// The decision.
    routing: Routing,
    /// What Jev answered, when Jev made the decision, and `None` for the
    /// model router's. Nothing in the engine reads it.
    judgement: Option(Judgement),
  )

  /// The router stopped a ticket on a person's explicit message.
  RoutedStop(
    /// The person's message.
    trigger: TriggerId,
    /// The ticket to stop.
    ticket: TicketId,
  )

  /// The router ignored a candidate.
  RoutedIgnore(
    /// The ignored candidate.
    trigger: TriggerId,
    /// What Jev answered, when Jev declined it.
    judgement: Option(Judgement),
  )

  /// The router answered an offered post of the owner's, and no work follows.
  /// The answer's text is the host's record, written beside this event.
  RoutedAnswer(
    /// The owner's post.
    trigger: TriggerId,
  )

  /// The router opened a ticket for part of a post of the owner's, with a note
  /// of its own to the worker (`project/direct`).
  RouterOpened(
    /// The post it cites, which the ticket's authority comes from.
    post: TriggerId,
    /// The note, which opens the ticket and gives it its id.
    note: Note,
    /// The capped title.
    title: model.TicketTitle,
    /// The catalogue agent, or none for the `[roles]` default.
    agent: Option(String),
  )

  /// The router wrote to a ticket's worker.
  RouterWrote(
    /// The ticket.
    ticket: TicketId,
    /// The note.
    note: Note,
    /// The post of the owner's it cites, which an ended ticket needs.
    post: Option(TriggerId),
  )

  /// The router gave a ticket another title.
  RouterRenamed(
    /// The ticket.
    ticket: TicketId,
    /// The capped title.
    title: model.TicketTitle,
  )

  /// The router closed a ticket whose work needs nothing more.
  RouterClosed(
    /// The ticket.
    ticket: TicketId,
  )

  /// From here on the router is told when a ticket's work comes to rest
  /// (`project/news`). The host records it once, so that a ledger from before it
  /// replays without any news.
  RouterHears

  /// The host woke the router with tickets that came to rest.
  RouterTold(
    /// System time in milliseconds, which the limits on wakes are counted by.
    at_ms: Int,
    /// The tickets.
    tickets: List(TicketId),
  )

  /// The router wrote to the owner without being asked. The text is the host's
  /// record, written beside this event.
  RouterSaid(
    /// The message.
    note: Note,
    /// Whether it wants an answer.
    intent: Intent,
  )

  /// From here on an owner's posts are offered in a batch of their own, ahead of
  /// the rest. Batches are not recorded, only recomputed, so a ledger from before
  /// this rule must replay under the one it was written with. The host records
  /// this once, and every line before it keeps the old batches.
  OwnerPostsApart

  /// Jev chose the catalogue agent for the work an offered candidate may open.
  /// It is its own event, committed before the routing, because the agent
  /// decides which models a worker uses and a build that did not know it must
  /// refuse the ledger and not start a ticket on the wrong one.
  AgentChosen(
    /// The offered candidate.
    trigger: TriggerId,
    /// The catalogue entry's name.
    agent: String,
  )

  /// The router's turn ended. Candidates it left unrouted go back to the queue.
  RouterTurnEnded

  /// A person queued a stored trigger for a fresh evaluation.
  Requeued(
    /// The stored trigger.
    trigger: TriggerId,
    /// Who asked.
    by: PrincipalId,
  )

  /// A person set the mode of one source and rule.
  ModeSet(
    /// The source.
    source: SourceId,
    /// The rule.
    rule: RuleId,
    /// The new mode.
    mode: Mode,
  )

  /// The evaluation instrument produced a verdict for one source and rule.
  VerdictRecorded(
    /// The source.
    source: SourceId,
    /// The rule.
    rule: RuleId,
    /// The policy version, prompt revision and model it was measured under.
    pin: Pin,
    /// What it found.
    outcome: VerdictOutcome,
    /// What it covers, kept so a person can read what a pass claims.
    covers: Covers,
  )

  /// The policy version changed. Pairs whose verdict is no longer current
  /// return to `Observe`.
  PolicyVersionSet(
    /// The new version.
    version: String,
  )

  /// The host read the router's prompt revision and model. Pairs whose
  /// verdict was measured under others return to `Observe`.
  RouterPinSet(
    /// A digest of the router's prompt and tool descriptions.
    prompt_revision: String,
    /// The model the router runs.
    model: String,
  )

  /// A person judged a recorded trigger. A later label of the same trigger
  /// replaces the earlier one.
  Labelled(
    /// The trigger.
    trigger: TriggerId,
    /// The judgement.
    label: Label,
    /// Who judged. Only the owner reaches this, through the host.
    by: PrincipalId,
  )

  /// The project's token ceiling was reached or lifted.
  CeilingChanged(
    /// The new state.
    ceiling: Ceiling,
  )

  /// The host created or recovered the session for an assignment.
  SessionBound(
    /// The ticket.
    ticket: TicketId,
    /// The assignment's sequence number.
    seq: Int,
    /// The catalogue's session id.
    session: SessionId,
  )

  /// The assignment's session is running.
  AssignmentLive(
    /// The ticket.
    ticket: TicketId,
    /// The assignment's sequence number.
    seq: Int,
  )

  /// The assignment's session ended.
  AssignmentEnded(
    /// The ticket.
    ticket: TicketId,
    /// The assignment's sequence number.
    seq: Int,
    /// How it ended.
    end: SessionEnd,
  )

  /// The host gave up on an assignment's worker before it reported anything:
  /// the session would not start after the host's attempts, or it was lost.
  /// The reason is the host's own sentence about the failure.
  WorkerFailed(
    /// The ticket.
    ticket: TicketId,
    /// The assignment's sequence number.
    seq: Int,
    /// What failed, in the host's words.
    why: String,
  )

  /// A worker reported. `head` is the commit the host read from its branch when the
  /// host had one to hand; a report committed from the worker's own call
  /// carries `NoHead`, and the host reads the branch afterwards when the
  /// engine asks (`ObserveHead`).
  Reported(
    /// The ticket.
    ticket: TicketId,
    /// The reporting assignment.
    seq: Int,
    /// The worker's closed-set status.
    report: Report,
    /// The commit the host read from the branch.
    head: Head,
  )

  /// The host read the head of an idle worker's branch, because the engine
  /// asked for it. The head carries the host's verdict on the protected
  /// paths, so a worker cannot say that its diff is clean.
  HeadObserved(
    /// The ticket.
    ticket: TicketId,
    /// The assignment whose worktree was read.
    seq: Int,
    /// The commit the host read from the branch.
    head: Head,
  )

  /// The host will not run the check or open a pull request on its own, and
  /// says why, so a person decides. It names the commit it was about, and it
  /// is stale once the head has moved.
  ReviewRequested(
    /// The ticket.
    ticket: TicketId,
    /// The head the host was working on.
    commit: CommitId,
    /// Why a person must look.
    reason: ReviewReason,
  )

  /// A person answered a question, echoing its sequence number.
  Answered(
    /// The ticket.
    ticket: TicketId,
    /// The question's sequence number.
    question: Int,
    /// Who answered.
    by: PrincipalId,
  )

  /// An input did not reach the worker.
  InputFailed(
    /// The ticket.
    ticket: TicketId,
    /// The input.
    trigger: TriggerId,
  )

  /// An input reached the worker after an earlier failure.
  InputDelivered(
    /// The ticket.
    ticket: TicketId,
    /// The input.
    trigger: TriggerId,
  )

  /// The host's check finished.
  CheckFinished(
    /// The ticket.
    ticket: TicketId,
    /// The result.
    result: CheckResult,
  )

  /// A person published the ticket's head: past the check when it has no
  /// pass, and as verified when the check passed at that commit.
  PersonPublished(
    /// The ticket.
    ticket: TicketId,
    /// Who published.
    by: PrincipalId,
    /// The commit they published.
    commit: CommitId,
  )

  /// The host published an idle worker's head in a project that has no check
  /// and whose settings publish such work without a person
  /// (protocol-change/174). No check ran and nobody read the commit.
  PublishedUnchecked(
    /// The ticket.
    ticket: TicketId,
    /// The commit that was published.
    commit: CommitId,
  )

  /// A person stopped a ticket. The ticket never resumes.
  PersonStopped(
    /// The ticket.
    ticket: TicketId,
    /// Who stopped it.
    by: PrincipalId,
  )

  /// A person accepted a ticket's work and closed it. Unlike a stop, the
  /// mandate stands, so the ticket can be resumed.
  PersonClosed(
    /// The ticket.
    ticket: TicketId,
    /// Who closed it.
    by: PrincipalId,
  )

  /// A person asked for a new assignment on a stalled ticket.
  RetryRequested(
    /// The ticket.
    ticket: TicketId,
    /// Who asked.
    by: PrincipalId,
  )

  /// A person asked for the check to run again on the commit it already judged.
  RecheckRequested(
    /// The ticket.
    ticket: TicketId,
    /// Who asked.
    by: PrincipalId,
  )

  /// The host opened the ticket's pull request.
  PullRequestOpened(
    /// The ticket.
    ticket: TicketId,
    /// The pull request.
    pull_request: PullRequestRef,
  )

  /// The ticket ended.
  Concluded(
    /// The ticket.
    ticket: TicketId,
    /// How it ended.
    outcome: Outcome,
  )
}

/// A request the actor performs. The engine only returns these.
pub type Effect {
  /// Create or recover the session under `key` and start it on the ticket.
  StartSession(
    /// The ticket.
    ticket: TicketId,
    /// The assignment's sequence number.
    seq: Int,
    /// The idempotency key, see `model.request_key`.
    key: String,
    /// The mandate the worker's policy derives from.
    mandate: Mandate,
  )

  /// Hand a stored trigger, or a person's answer (`model.answer_id`), to the
  /// worker of assignment `seq`. The worker
  /// reads the original text through its reference.
  Deliver(
    /// The ticket.
    ticket: TicketId,
    /// The assignment that receives it.
    seq: Int,
    /// The trigger.
    trigger: TriggerId,
  )

  /// Show the router up to twenty candidates, explicit ones first.
  OfferCandidates(
    /// The candidates in order.
    triggers: List(TriggerId),
  )

  /// Wake the router with tickets that came to rest. The host writes the text
  /// from the tickets as they are when it sends it.
  TellRouter(
    /// The tickets, in the order they came to rest.
    tickets: List(TicketId),
  )

  /// Run the project's check at a commit.
  RequestCheck(
    /// The ticket.
    ticket: TicketId,
    /// The commit to check.
    commit: CommitId,
  )

  /// Read the head of the idle worker's branch and report it as
  /// `HeadObserved`. The engine asks because only the host can read a
  /// worktree and decide which paths are protected.
  ObserveHead(
    /// The ticket.
    ticket: TicketId,
    /// The assignment whose worktree to read.
    seq: Int,
  )

  /// Push the ticket's branch to the remote and open its pull request, when
  /// the project's `publish` setting allows it.
  PublishBranch(
    /// The ticket.
    ticket: TicketId,
    /// The remote branch, see `model.branch_name`.
    branch: String,
    /// The commit to publish.
    commit: CommitId,
  )

  /// End the live sessions of a stopped or concluded ticket.
  StopSession(
    /// The ticket.
    ticket: TicketId,
    /// The assignment whose session to stop.
    seq: Int,
  )
}

/// Why the engine did not apply an event. The state is unchanged.
pub type Refusal {
  /// The event names a ticket the state does not hold.
  UnknownTicket(ticket: TicketId)

  /// The event names a trigger the state does not hold.
  UnknownTrigger(trigger: TriggerId)

  /// The assignment does not exist or is not in the state the event needs.
  UnknownAssignment(ticket: TicketId, seq: Int)

  /// The router answered a trigger it was not offered.
  NotOffered(trigger: TriggerId)

  /// The trigger was not admitted by the gate.
  TriggerNotAdmitted(trigger: TriggerId)

  /// The gate refuses to accept the inferred trigger.
  AcceptRefused(reason: gate.AcceptRefusal)

  /// The trigger is not a person's explicit message, so it cannot stop work.
  NotAPersonsMessage(trigger: TriggerId)

  /// The post has opened as many tickets as one post may.
  TooManyTickets(post: TriggerId)

  /// The router has written to this worker as often as it may before the worker
  /// reports.
  TooManyNotes(ticket: TicketId)

  /// No ticket the wake names has come to rest since the router was told, or a
  /// wake may not go out now.
  NothingToTell

  /// The router has written to the owner as often as it may within the hour.
  SaidEnough

  /// The trigger is not a post of the owner's, and only the owner is answered.
  NotTheOwnersPost(trigger: TriggerId)

  /// The thread has had as many answers to agents as it takes before a person
  /// writes in it again.
  AnsweredEnough(trigger: TriggerId)

  /// An inferred trigger cannot join a ticket whose mandate is explicit. The
  /// router may accept it instead, which opens an inferred ticket of its own.
  InferredOntoExplicit(trigger: TriggerId, ticket: TicketId)

  /// A person withdrew the mandate, and the ticket never resumes.
  TicketWithdrawn(ticket: TicketId)

  /// The ticket has ended and cannot take this event.
  TicketEnded(ticket: TicketId)

  /// The ticket is still open, so there is nothing to resume.
  TicketNotEnded(ticket: TicketId)

  /// The assignment or check is out of date.
  Stale(ticket: TicketId)

  /// The ticket has an active assignment already.
  AssignmentActive(ticket: TicketId)

  /// The ticket is already in line for a session.
  AlreadyWanted(ticket: TicketId)

  /// The event's state change is not allowed from the ticket's readiness.
  NotPublishable(ticket: TicketId)

  /// `Auto` was set for a pair with no current passing verdict.
  VerdictRequired(source: SourceId, rule: RuleId)

  /// The trigger cannot be labelled: it is unknown, or no rule matched it, so
  /// there is no source and rule pair for the label to count toward.
  NotLabellable(trigger: TriggerId)

  /// The stored trigger cannot be requeued in its present state.
  NotRequeueable(trigger: TriggerId)

  /// The answer does not echo the open question.
  StaleAnswer(ticket: TicketId)

  /// No check failed at the head, or gave no result, so there is nothing to
  /// run again.
  NothingToRecheck(ticket: TicketId)

  /// A conclusion must be `Merged`, `Closed` or `Abandoned`; a person's stop
  /// is its own command.
  NotAConclusion(ticket: TicketId)
}
