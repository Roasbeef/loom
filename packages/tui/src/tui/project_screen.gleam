//// The project board screen: what needs the owner in a project, and a way to
//// settle it from the terminal (protocol-change/106).
////
//// The screen is the session picker's sibling. It is an overlay over the
//// conversation, it owns a pure `State`, `update` turns a key into an
//// `Action` for the shell, and `render` draws the state. The shell turns an
//// action into a daemon control job and files the reply back through
//// `observe`, `observed_ticket` or `answer_refused`, so nothing here performs
//// I/O.
////
//// A project has few tickets that need a person and many that do not, so the
//// list shows only the first kind by default. They are grouped by the stage
//// word the daemon sent, most urgent first, and everything else is one line:
//// that nothing else needs the owner, and how many tickets are working or
//// queued. `a` widens the list to every ticket. Enter on a ticket opens its
//// page, which says why the ticket was allowed, shows the worker's question
//// with an answer input, lists the messages the worker was given, and offers
//// the worker's session.
////
//// Two facts about the data decide the design. The board is a poll, and the
//// daemon's `revision` says whether anything changed, so `observe` keeps the
//// board it has when the new one has the same revision, and the shell skips the
//// repaint. And an answer echoes the question's sequence number as the ticket
//// displayed it: the daemon refuses an answer to a question that has since
//// changed, `answer_refused` says so in words, and the screen keeps the
//// person's draft so that the text is not lost.
////
//// The labelling page is also where a rule is controlled. `0`, `1` and `2` set
//// its mode to off, observe or auto, and the daemon alone decides whether
//// `auto` is allowed: its refusal sentence is shown as sent. `r` runs a replay
//// verdict, which costs nothing. `L` moves to a confirmation page that states
//// the labelled count and the model calls a live run will make, and Enter on
//// that page is the only way to a live request. A live run replies that it
//// started, and its progress and outcome are read from the board's `run`
//// object, which the screen takes from every read because a run moves no
//// ledger revision.
////
//// Two pages are not about tickets, and are modules of their own. `i` opens the
//// project's page (`tui/project_details`): its texts, its sessions, and archiving
//// it. `t` opens its conversation (`tui/project_talk`). Both keep their state here
//// while the person is on another page, so a half-written message or a send in
//// flight outlives a look at the board. A project that is archived has no board,
//// so the screen opens on its own page then, which is where it is restored.
////
//// All ticket text is external. `session_view/project_board` makes each string
//// safe when it decodes, and this module draws it as text only.
////
//// ## Flow
////
//// `new` → `observe` → `update` → `render`
////
//// 1. `new` opens the screen for a workspace with nothing read yet.
//// 2. `observe` files a board read, `observed_ticket` a ticket read, and
////    `answer_refused` or `answered` the outcome of an answer.
//// 3. `update` dispatches by page: `listing` for the board, `reading` for one
////    ticket, whose keys depend on whether the answer input or the actions
////    have the focus, and `on_details` and `on_talk` for the two pages that are
////    modules of their own.
//// 4. `render` draws the page that `page_lines` gives, such as `list_lines` or
////    `ticket_lines`, under a frame and ends with `help_line`.

import etui/buffer
import etui/geometry.{type Rect}
import etui/keys
import etui/span
import etui/style
import etui/text
import etui/widgets/block
import etui/widgets/paragraph
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import session_view/project_board as board
import session_view/project_conversation.{type Conversation}
import session_view/project_held
import session_view/project_notebook
import session_view/project_place
import session_view/text_hygiene
import tui/project_details
import tui/project_rows.{type Row}
import tui/project_talk
import tui/theme

/// The most bytes of an answer the input accepts. The daemon takes more; this
/// is the size of a reply a person types into a terminal.
const draft_limit = 4096

/// The width of the age column. The largest real age is a few thousand days.
const age_width = 6

/// The most cells of the project's name in the title.
const title_width = 40

/// The most input messages a ticket page draws, each cut to a few rows.
const inputs_shown = 5

/// Which tickets the list draws.
pub type Scope {
  /// Only tickets that need a person, grouped by stage, and one line for the
  /// rest.
  NeedsYou

  /// Every ticket on the page, grouped by stage.
  Everything
}

/// Where the keyboard goes on a ticket's page.
pub type Focus {
  /// Typing writes the answer to the worker's question.
  Answering

  /// Letters are actions: open the worker's session, close, retry.
  Acting
}

/// The page the screen shows.
pub type Page {
  /// The board.
  Listing

  /// One ticket.
  Reading(
    /// The ticket's id.
    ticket: String,
    /// Where the keyboard goes.
    focus: Focus,
    /// The answer being typed.
    draft: String,
  )

  /// The recorded triggers of one rule, one at a time, for the owner to judge.
  /// A verdict needs about thirty labels, and this is where they are given.
  Labelling(
    /// The rule being labelled.
    rule: String,
    /// How many candidates the owner passed over, so the next one is shown.
    skipped: Int,
  )

  /// Waiting for the owner to confirm a live verdict. A live run spends about
  /// three model calls per labelled trigger, so no key on the labelling page
  /// starts one: the only way to a live request is Enter on this page.
  Confirming(
    /// The rule the run would measure.
    rule: String,
    /// The labelled triggers the run would measure.
    labelled: Int,
  )

  /// The project's texts and sessions, whose state is `State.details`.
  Details

  /// The replies that wait for the owner, one at a time. Sending one posts it
  /// under the owner's account, so the whole text is on the page with the key.
  Replying(
    /// How many the owner passed over, so the next one is shown.
    skipped: Int,
  )

  /// The conversation with the router, whose state is `State.talk`.
  Talking
}

/// Everything the screen knows. It holds what the daemon last said and what the
/// person is doing, and nothing about how to ask.
pub type State {
  State(
    /// The workspace the screen was opened for, which names the project.
    workspace: String,
    /// The project's id, once a read has named it.
    project: Option(String),
    /// The board as last read; none until the first read answers.
    board: Option(board.Board),
    /// The open ticket as last read, which may belong to a ticket other than
    /// the open page's until its read answers.
    detail: Option(board.Detail),
    /// Which tickets the list draws.
    scope: Scope,
    /// The highlighted row, an index into `visible`.
    selected: Int,
    /// The page.
    page: Page,
    /// The last refusal or confirmation, in words.
    notice: String,
    /// Whether the shell may read the board now.
    poll: Poll,
    /// The triggers waiting for a label, as last read for the rule being
    /// labelled. None until the read answers, and again after a label so the
    /// list is read afresh.
    labels: Option(board.Labels),
    /// The project's own page.
    details: project_details.State,
    /// The project's conversation.
    talk: project_talk.State,
  )
}

/// When the board is read next. The time is the terminal's monotonic clock,
/// which can be negative on the BEAM, so "due now" is a case of its own and
/// not a time of zero.
pub type Poll {
  /// Read at the next tick.
  PollDue

  /// Read once the clock reaches this time.
  PollResting(
    /// The monotonic time, in milliseconds, at which the rest ends.
    until_ms: Int,
  )
}

/// What the shell should do after a key.
pub type Action {
  /// Keep the screen with this state.
  Continue(state: State)

  /// Leave the screen.
  Close

  /// Keep the screen with this state, and read what it is due for now and not at
  /// the next tick.
  Look(state: State)

  /// Read this ticket, with the page already switched to it.
  Open(state: State, ticket: String)

  /// Send an answer to the ticket's question, echoing its sequence number.
  Send(state: State, ticket: String, seq: Int, text: String)

  /// Close the ticket: the person accepted its work.
  Accept(state: State, ticket: String)

  /// Ask for a new assignment on the ticket.
  Retry(state: State, ticket: String)

  /// Run the check again on the commit it already judged.
  Recheck(state: State, ticket: String)

  /// Publish the ticket's latest commit, past its check if that did not pass.
  Publish(state: State, ticket: String)

  /// Send or drop the waiting reply this key names.
  Rule(state: State, key: String, ruling: project_held.Ruling)

  /// Put the ticket's latest commit on a branch of the owner's repository.
  Land(state: State, ticket: String)

  /// Withdraw the ticket's mandate for good.
  Stop(state: State, ticket: String)

  /// Open this worker session.
  Worker(session: String)

  /// Show the labelling page for this rule. The shell reads its candidates.
  Label(state: State, rule: String)

  /// Record the owner's judgement of a recorded trigger.
  Judge(state: State, trigger: String, judgement: board.Judgement)

  /// Set the rule's mode. The daemon decides whether `auto` is allowed.
  SetMode(state: State, rule: String, mode: board.RuleMode)

  /// Run a verdict for the rule. A live run is produced only after the
  /// owner confirmed it.
  RunVerdict(state: State, rule: String, lane: board.Lane)

  /// Write one of the project's texts over the revision that was read.
  Save(state: State, field: project_place.Field, text: String, revision: Int)

  /// Put a session in the project.
  AddSession(state: State, session: String)

  /// Take a session out of the project.
  RemoveSession(state: State, session: String)

  /// Put the project away.
  Archive(state: State)

  /// Bring the project back.
  Restore(state: State)

  /// Start a session that is in the project from its first prompt.
  NewSession(state: State)

  /// Send the router a message. The shell gives it an id and queues it.
  Post(state: State, text: String)
}

/// The screen for a workspace, before any read has answered.
///
/// ## Examples
///
/// ```gleam
/// assert project_screen.new("/work/repo").board == None
/// ```
pub fn new(workspace: String) -> State {
  State(
    workspace:,
    project: None,
    board: None,
    detail: None,
    scope: NeedsYou,
    selected: 0,
    page: Listing,
    notice: "",
    poll: PollDue,
    labels: None,
    details: project_details.new(),
    talk: project_talk.new(),
  )
}

/// Files a board read. A board with the revision the screen already holds
/// changes nothing, so the shell can compare the two states and skip the
/// repaint; a board with a new revision replaces it and keeps the highlight on
/// the same ticket when that ticket is still there.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.observe(state, decoded_board, now_ms)
/// ```
pub fn observe(state: State, fresh: board.Board, now_ms: Int) -> State {
  let rested =
    State(..state, poll: PollResting(until_ms: now_ms + board.refresh_ms))

  // A board with the revision already held replaces nothing, so the picture
  // stays as it was and the shell does not repaint. A new revision replaces the
  // board and keeps the highlight on the same ticket when it is still there.
  // The exceptions are held apart from the ledger. One is the rules: a live verdict run is held in the daemon's
  // memory and moves no ledger sequence, so the revision does not change while
  // a run progresses, and the rules are taken from every read. A source's note
  // is held the same way, because a rate limit ends with no ledger sequence,
  // and so are the comparison of the tickets' commits and the replies that wait.
  case state.board {
    Some(held) if held.revision == fresh.revision ->
      State(
        ..rested,
        project: Some(fresh.project),
        board: Some(
          board.Board(
            ..held,
            rules: fresh.rules,
            notes: fresh.notes,
            overlaps: fresh.overlaps,
            held: fresh.held,
          ),
        ),
      )
    Some(_) | None -> {
      let highlighted = option.map(selected_ticket(state), fn(each) { each.id })
      let next =
        State(..rested, project: Some(fresh.project), board: Some(fresh))
      State(..next, selected: reselect(next, highlighted))
    }
  }
}

/// Files a ticket read. It is kept only for the ticket the page is on, so a
/// slow reply for a ticket the person has left changes nothing.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.observed_ticket(state, decoded_detail)
/// ```
pub fn observed_ticket(state: State, detail: board.Detail) -> State {
  case state.page {
    Reading(ticket:, ..) if ticket == detail.ticket.id ->
      State(..state, detail: Some(detail))
    Reading(..)
    | Listing
    | Labelling(..)
    | Confirming(..)
    | Replying(..)
    | Details
    | Talking -> state
  }
}

/// Files a read of the triggers waiting for a label. It is kept only while the
/// page is labelling that rule, so a slow reply for a page the owner has left
/// changes nothing.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.observed_labels(state, decoded_labels)
/// ```
pub fn observed_labels(state: State, found: board.Labels) -> State {
  case state.page {
    Labelling(rule:, ..) if rule == found.rule ->
      State(..state, labels: Some(found))
    Labelling(..)
    | Reading(..)
    | Listing
    | Confirming(..)
    | Replying(..)
    | Details
    | Talking -> state
  }
}

/// Records that a label was accepted. The candidates are read afresh and the
/// board is due, so the rule's labelled count moves.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.labelled(state)
/// ```
pub fn labelled(state: State) -> State {
  case state.page {
    Labelling(rule:, ..) ->
      State(
        ..state,
        page: Labelling(rule:, skipped: 0),
        labels: None,
        notice: "Labelled.",
        poll: PollDue,
      )
    Reading(..) | Listing | Confirming(..) | Replying(..) | Details | Talking ->
      state
  }
}

/// Records that the daemon accepted a change on a rule. The notice says what
/// happened, and the board is due at once so the rule's mode, verdict and run
/// are read as the daemon now has them.
///
/// ## Examples
///
/// ```gleam
/// assert project_screen.settled(project_screen.new("/w"), "Done.").notice
///   == "Done."
/// ```
pub fn settled(state: State, words: String) -> State {
  State(..state, notice: text_hygiene.single_line(words), poll: PollDue)
}

/// The rule the labelling page is on, when it is on one.
///
/// ## Examples
///
/// ```gleam
/// assert project_screen.labelling_rule(project_screen.new("/w")) == None
/// ```
pub fn labelling_rule(state: State) -> Option(String) {
  case state.page {
    Labelling(rule:, ..) -> Some(rule)
    Reading(..) | Listing | Confirming(..) | Replying(..) | Details | Talking ->
      None
  }
}

/// Records that an answer was accepted: the draft is cleared and the notice
/// says so. The next read shows the ticket as the daemon now has it.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.answered(state)
/// ```
pub fn answered(state: State) -> State {
  case state.page {
    Reading(ticket:, ..) ->
      State(
        ..state,
        page: Reading(ticket:, focus: Acting, draft: ""),
        notice: "Answer queued for the worker.",
        poll: PollDue,
      )
    Listing
    | Labelling(..)
    | Confirming(..)
    | Replying(..)
    | Details
    | Talking -> state
  }
}

/// Records a refused answer in words and keeps the draft, so the person can
/// read the new question and send the text again if it still fits. A read is
/// due at once, so the new question is on screen.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.answer_refused(state, "conflict")
/// ```
pub fn answer_refused(state: State, code: String) -> State {
  State(..state, notice: board.answer_refusal_words(code), poll: PollDue)
}

/// Records that a request the daemon took will show on the next read, and
/// asks for that read at once.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.requested(state, "The check will run again.")
/// ```
pub fn requested(state: State, words: String) -> State {
  State(..state, notice: text_hygiene.single_line(words), poll: PollDue)
}

/// Records a publish the daemon took. It says what the ticket's check had made
/// of the commit, from the page the person was looking at when they asked, so a
/// publish past a failed check is never silent.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.published(state)
/// ```
pub fn published(state: State) -> State {
  // The words come from the check the page showed when the person asked, which
  // the publish has not yet changed.
  let past = case state.page {
    Reading(ticket:, ..) -> published_words(current(state, ticket))
    Listing
    | Labelling(..)
    | Confirming(..)
    | Replying(..)
    | Details
    | Talking -> "Published."
  }

  State(..state, notice: past, poll: PollDue)
}

/// What a publish went past, for the ticket as the page showed it.
fn published_words(shown: Option(board.Ticket)) -> String {
  case shown {
    Some(board.Ticket(check: Some(check), ..)) ->
      case check.outcome {
        board.CheckPassed -> "Published. Its check had passed."
        board.CheckFailed -> "Published past a failed check."
        board.CheckOverridden
        | board.CheckUnfinished
        | board.CheckWaiting
        | board.CheckUnknown(_) -> "Published without a passing check."
      }
    Some(_) | None -> "Published without a passing check."
  }
}

/// Records a failure the screen cannot act on, such as a lost connection.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.failed(state, "the daemon did not answer")
/// ```
pub fn failed(state: State, reason: String) -> State {
  State(..state, notice: text_hygiene.single_line(reason))
}

/// Records a job that did not complete. Whatever the two pages had in flight is
/// theirs again: a message stays in its input, and a read can be asked for once
/// more.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.lost(state, "daemon control timed out")
/// ```
pub fn lost(state: State, reason: String) -> State {
  State(
    ..state,
    details: project_details.failed(state.details),
    talk: project_talk.failed(state.talk),
  )
  |> failed(reason)
}

/// Opens the page of a project that is archived, in place of the board it does
/// not have.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.put_away(state, "p-1a2b3c")
/// ```
pub fn put_away(state: State, project: String) -> State {
  State(
    ..state,
    project: Some(project),
    page: Details,
    details: project_details.due(state.details),
  )
}

/// Files a read of the project's record, with the sessions of the catalogue and
/// the one the terminal is attached to.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.observed_place(state, place, known, session)
/// ```
pub fn observed_place(
  state: State,
  fresh: project_place.Place,
  known: List(project_details.Known),
  attached: String,
) -> State {
  let details = project_details.observed(state.details, fresh, known, attached)
  State(..state, details:)
}

/// Files the record the daemon answered a change of the project with.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.place_changed(state, place, "Saved.")
/// ```
pub fn place_changed(
  state: State,
  fresh: project_place.Place,
  words: String,
) -> State {
  let details = project_details.changed(state.details, fresh)
  State(..state, details:, notice: words)
}

/// Files the record that the daemon answered the save of a text with.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.text_saved(state, place, project_place.Name, "loom", "Saved.")
/// ```
pub fn text_saved(
  state: State,
  fresh: project_place.Place,
  field: project_place.Field,
  text: String,
  words: String,
) -> State {
  let details = project_details.saved(state.details, fresh, field, text)
  State(..state, details:, notice: words)
}

/// Files a session that was put in the project.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.session_added(state, "s-1", "The session is in this project now.")
/// ```
pub fn session_added(state: State, session: String, words: String) -> State {
  let details = project_details.added(state.details, session)
  State(..state, details:, notice: words)
}

/// Files a session that was taken out of the project.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.session_removed(state, "s-1", "The session is out.")
/// ```
pub fn session_removed(state: State, session: String, words: String) -> State {
  let details = project_details.removed(state.details, session)
  State(..state, details:, notice: words)
}

/// Files a refused change of the project. A text being written stays where it is.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.place_refused(state, "conflict", "the project changed")
/// ```
pub fn place_refused(state: State, code: String, message: String) -> State {
  let words = project_details.refusal_words(state.details, code, message)
  State(..state, details: project_details.refused(state.details, code))
  |> failed(words)
}

/// Files a page of the conversation: the newest, or the one before the line that
/// was asked for.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.observed_talk(state, page, None, now_ms)
/// ```
pub fn observed_talk(
  state: State,
  page: Conversation,
  before: Option(Int),
  now_ms: Int,
) -> State {
  // Only the newest page is a poll, so only it starts a rest.
  case before {
    None ->
      State(
        ..state,
        talk: project_talk.refreshed(state.talk, page),
        poll: PollResting(until_ms: now_ms + board.refresh_ms),
      )
    Some(asked) ->
      State(..state, talk: project_talk.extended(state.talk, asked, page))
  }
}

/// Queues a message for the router. `fresh` is the id it is sent under.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.posting(state, "what is left?", "tui-1")
/// ```
pub fn posting(state: State, text: String, fresh: String) -> State {
  State(..state, talk: project_talk.queued(state.talk, text, fresh))
}

/// Files a message the daemon took, and reads the conversation at once to show
/// it.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.posted(state, "tui-1")
/// ```
pub fn posted(state: State, request: String) -> State {
  State(..state, talk: project_talk.sent(state.talk, request), poll: PollDue)
}

/// Files a message the daemon refused. It stays in the input.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.post_refused(state, "unavailable", "unavailable")
/// ```
pub fn post_refused(state: State, code: String, message: String) -> State {
  State(..state, talk: project_talk.failed(state.talk))
  |> failed(project_place.refusal_words(code, message))
}

/// Records the size of the terminal, which the conversation scrolls by.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.resized(state, geometry.rect_new(0, 0, 120, 40))
/// ```
pub fn resized(state: State, screen: Rect) -> State {
  let #(_, body, _) = areas(screen)
  let talk = project_talk.resized(state.talk, body.size.width, body.size.height)
  State(..state, talk:)
}

/// Whether two states draw the same picture. The poll state and nothing else
/// differs between a state and the one `observe` makes from an unchanged
/// board.
///
/// ## Examples
///
/// ```gleam
/// assert project_screen.same_picture(state, state)
/// ```
pub fn same_picture(a: State, b: State) -> Bool {
  State(..a, poll: PollDue) == State(..b, poll: PollDue)
}

/// Whether the shell should read the board now: no rest is pending, or the rest
/// after the last answer has passed.
///
/// ## Examples
///
/// ```gleam
/// assert project_screen.poll_due(project_screen.new("/w"), 0)
/// ```
pub fn poll_due(state: State, now_ms: Int) -> Bool {
  case state.poll {
    PollDue -> True
    PollResting(until_ms:) -> now_ms >= until_ms
  }
}

/// Holds the poll until `until_ms`, as after a failed read.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.rest(state, now_ms + 5000)
/// ```
pub fn rest(state: State, until_ms: Int) -> State {
  State(..state, poll: PollResting(until_ms:))
}

/// The tickets the list draws, in the order it draws them: the board's
/// tickets in reading order, narrowed by the scope.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.visible(state)
/// ```
pub fn visible(state: State) -> List(board.Ticket) {
  case state.board {
    None -> []
    Some(held) ->
      case state.scope {
        Everything -> board.ordered(held.tickets)
        NeedsYou -> board.needing(held)
      }
  }
}

/// The highlighted ticket, if the list has one.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.selected_ticket(state)
/// ```
pub fn selected_ticket(state: State) -> Option(board.Ticket) {
  visible(state)
  |> list.drop(state.selected)
  |> list.first
  |> option.from_result
}

/// The id of the ticket the page is on, if it is on one.
///
/// ## Examples
///
/// ```gleam
/// assert project_screen.open_ticket(project_screen.new("/w")) == None
/// ```
pub fn open_ticket(state: State) -> Option(String) {
  case state.page {
    Reading(ticket:, ..) -> Some(ticket)
    Listing
    | Labelling(..)
    | Confirming(..)
    | Replying(..)
    | Details
    | Talking -> None
  }
}

/// Handles one key.
///
/// ## Examples
///
/// ```gleam
/// assert project_screen.update(keys.Escape, project_screen.new("/w"))
///   == project_screen.Close
/// ```
pub fn update(key: keys.Key, state: State) -> Action {
  case state.page {
    Listing -> listing(key, state)
    Reading(ticket:, focus:, draft:) ->
      reading(key, state, ticket, focus, draft)
    Labelling(rule:, skipped:) -> labelling(key, state, rule, skipped)
    Confirming(rule:, ..) -> confirming(key, state, rule)
    Replying(skipped:) -> replying(key, state, skipped)
    Details -> on_details(project_details.update(key, state.details), state)
    Talking -> on_talk(project_talk.update(key, state.talk), state)
  }
}

/// Handles pasted text. It goes into the input that has the keyboard, and is
/// ignored where there is none, so that a paste cannot be read as a list key.
///
/// ## Examples
///
/// ```gleam
/// assert project_screen.update_pasted("a", project_screen.new("/w"))
///   == project_screen.Continue(project_screen.new("/w"))
/// ```
pub fn update_pasted(pasted: String, state: State) -> Action {
  case state.page {
    Reading(ticket:, focus: Answering, draft:) ->
      answering(keys.Char(pasted), state, ticket, draft)
    Details ->
      on_details(project_details.update_pasted(pasted, state.details), state)
    Talking -> on_talk(project_talk.update_pasted(pasted, state.talk), state)
    Reading(focus: Acting, ..)
    | Listing
    | Labelling(..)
    | Confirming(..)
    | Replying(..) -> Continue(state)
  }
}

// --- keys --------------------------------------------------------------------

/// Keys on the board: move, widen, open, leave.
fn listing(key: keys.Key, state: State) -> Action {
  let last = int.max(0, list.length(visible(state)) - 1)

  // The movement keys change only the highlight, and Enter and `a` change the
  // page or the scope; nothing here asks the daemon for anything but Enter.
  case key {
    keys.Escape -> Close
    keys.Up ->
      Continue(State(..state, selected: int.max(0, state.selected - 1)))
    keys.Down ->
      Continue(State(..state, selected: int.min(last, state.selected + 1)))
    keys.Home -> Continue(State(..state, selected: 0))
    keys.End -> Continue(State(..state, selected: last))
    keys.Enter -> open_selected(state)

    // Widening or narrowing the list moves the rows under the cursor, so the
    // highlight goes back to the top rather than pointing at a stranger.
    keys.Char("a") ->
      Continue(State(..state, scope: other_scope(state.scope), selected: 0))
    keys.Char("r") -> Continue(State(..state, poll: PollDue))
    keys.Char("l") -> open_labelling(state)
    keys.Char("w") -> open_replies(state)
    keys.Char("i") -> open_page(state, Details)
    keys.Char("t") -> open_page(state, Talking)
    _ -> Continue(state)
  }
}

/// Opens one of the project's two pages, which are read by the project's id. The
/// board's first read finds the id, so before it there is nothing to open.
fn open_page(state: State, page: Page) -> Action {
  case state.project {
    None -> Continue(State(..state, notice: "The project is still being read."))
    Some(_) ->
      Look(
        State(
          ..state,
          page:,
          notice: "",
          poll: PollDue,
          details: project_details.due(state.details),
        ),
      )
  }
}

/// What a key on the project's page asks of the shell.
fn on_details(action: project_details.Action, state: State) -> Action {
  // The page's state goes back in with every answer, and a key that did what it
  // was meant to clears the last notice.
  let held = fn(details, notice) { State(..state, details:, notice:) }

  // Each answer but the first four is a request of the daemon.
  case action {
    project_details.Continue(details) -> Look(held(details, ""))
    project_details.Say(details, words) -> Continue(held(details, words))
    project_details.Leave -> leave_details(state)
    project_details.OpenSession(session) -> Worker(session)
    project_details.NewSession(details) -> NewSession(held(details, ""))
    project_details.Save(details, field, text, revision) ->
      Save(held(details, ""), field, text, revision)
    project_details.Add(details, session) ->
      AddSession(held(details, ""), session)
    project_details.Remove(details, session) ->
      RemoveSession(held(details, ""), session)
    project_details.Archive(details) -> Archive(held(details, ""))
    project_details.Restore(details) -> Restore(held(details, ""))
  }
}

/// Leaves the project's page for the board, or the screen when the project is
/// archived and has no board.
fn leave_details(state: State) -> Action {
  case project_details.standing(state.details) {
    project_place.Archived -> Close
    project_place.Active -> to_board(state)
  }
}

/// What a key on the conversation asks of the shell.
fn on_talk(action: project_talk.Action, state: State) -> Action {
  case action {
    project_talk.Continue(talk) -> Look(State(..state, talk:, notice: ""))
    project_talk.Say(talk, words) ->
      Continue(State(..state, talk:, notice: words))
    project_talk.Leave -> to_board(state)
    project_talk.Post(talk, text) ->
      Post(State(..state, talk:, notice: ""), text)
  }
}

/// The board, read afresh, because it was not polled while another page was open.
fn to_board(state: State) -> Action {
  Look(State(..state, page: Listing, notice: "", poll: PollDue))
}

/// Opens the labelling page on the first rule that still wants labels, or on
/// the first rule when all have enough. A project with no rule has nothing to
/// label, and the notice says so.
fn open_labelling(state: State) -> Action {
  // Before the first read there are no rules, which reads as none to label.
  let rules = case state.board {
    Some(held) -> held.rules
    None -> []
  }

  let wanting =
    list.find(rules, fn(each) { each.labelled < each.needed })
    |> result.lazy_or(fn() { list.first(rules) })

  // A rule found switches the page and asks the shell to read its candidates.
  case wanting {
    Ok(found) ->
      Label(
        State(
          ..state,
          page: Labelling(rule: found.name, skipped: 0),
          labels: None,
          notice: "",
        ),
        found.name,
      )
    Error(Nil) ->
      Continue(State(..state, notice: "This project has no rule to label."))
  }
}

/// Keys on the labelling page: judge the shown trigger, pass it over, or go
/// back.
fn labelling(
  key: keys.Key,
  state: State,
  rule: String,
  skipped: Int,
) -> Action {
  let shown = shown_candidate(state, skipped)

  // A judgement needs a trigger on screen, so y, n and s do nothing until the
  // candidates have been read. Escape always leaves.
  case key, shown {
    keys.Escape, _ ->
      Continue(State(..state, page: Listing, labels: None, notice: ""))
    keys.Char("y"), Some(found) -> Judge(state, found.trigger, board.ShouldTake)
    keys.Char("n"), Some(found) ->
      Judge(state, found.trigger, board.ShouldNotTake)
    keys.Char("s"), Some(_) ->
      Continue(State(..state, page: Labelling(rule:, skipped: skipped + 1)))

    // The mode keys always send the request. Whether `auto` is allowed is the
    // daemon's decision, and its refusal is shown as it was sent.
    keys.Char("0"), _ -> SetMode(state, rule, board.ModeOff)
    keys.Char("1"), _ -> SetMode(state, rule, board.ModeObserve)
    keys.Char("2"), _ -> SetMode(state, rule, board.ModeAuto)

    // A replay costs nothing and runs at once. A live run spends model calls,
    // so its key only moves to the confirmation page.
    keys.Char("r"), _ -> RunVerdict(state, rule, board.Replay)
    keys.Char("L"), _ ->
      Continue(
        State(
          ..state,
          page: Confirming(rule:, labelled: labelled_of(state, rule)),
          notice: "",
        ),
      )
    _, _ -> Continue(state)
  }
}

/// Keys on the live verdict confirmation: Enter starts the run, and anything
/// else that leaves the page does so without starting one. Every other key is
/// ignored, so a stray key cannot confirm.
fn confirming(key: keys.Key, state: State, rule: String) -> Action {
  let back = State(..state, page: Labelling(rule:, skipped: 0))

  // Enter is the confirmation and Escape the refusal. Both return to the
  // labelling page, and only Enter carries a request.
  case key {
    keys.Enter -> RunVerdict(State(..back, notice: ""), rule, board.Live)
    keys.Escape ->
      Continue(State(..back, notice: "The live verdict was not started."))
    _ -> Continue(state)
  }
}

/// The replies that wait for the owner, as the board last read them.
fn waiting(state: State) -> List(project_held.Held) {
  option.map(state.board, fn(held) { held.held }) |> option.unwrap([])
}

/// Opens the page of waiting replies, or says that there is none.
fn open_replies(state: State) -> Action {
  case waiting(state) {
    [] -> Continue(State(..state, notice: "No reply is waiting for you."))
    [_, ..] -> Continue(State(..state, page: Replying(skipped: 0), notice: ""))
  }
}

/// Keys on the waiting replies: send the one shown, drop it, pass it over, or go
/// back. With none on the page only leaving does anything.
fn replying(key: keys.Key, state: State, skipped: Int) -> Action {
  let shown = list.drop(waiting(state), skipped) |> list.first

  // A ruling names the reply by its key, so a board that moved in between can
  // not make it rule on another one.
  case key, shown {
    keys.Escape, _ -> to_board(state)
    keys.Char("y"), Ok(found) -> Rule(state, found.key, project_held.Send)
    keys.Char("d"), Ok(found) -> Rule(state, found.key, project_held.Discard)
    keys.Char("s"), Ok(_) ->
      Continue(State(..state, page: Replying(skipped: skipped + 1), notice: ""))
    _, _ -> Continue(state)
  }
}

/// The labelled triggers the board counts for a rule, or none when the rule is
/// not on the board.
fn labelled_of(state: State, rule: String) -> Int {
  rule_named(state, rule)
  |> option.map(fn(each) { each.labelled })
  |> option.unwrap(0)
}

/// The rule of the board with this name, if the board has been read.
fn rule_named(state: State, rule: String) -> Option(board.Rule) {
  case state.board {
    None -> None
    Some(held) ->
      list.find(held.rules, fn(each) { each.name == rule })
      |> option.from_result
  }
}

/// The trigger the labelling page shows: the candidates are taken in order,
/// and passing one over moves to the next, wrapping at the end.
fn shown_candidate(state: State, skipped: Int) -> Option(board.Candidate) {
  // Nothing is shown until the candidates have been read.
  case state.labels {
    None -> None
    Some(found) ->
      // An empty list shows nothing, and a longer one is indexed modulo its
      // length so a pass over the last one returns to the first.
      case list.length(found.candidates) {
        0 -> None
        count ->
          list.drop(found.candidates, skipped % count)
          |> list.first
          |> option.from_result
      }
  }
}

/// Opens the highlighted ticket's page. The keyboard starts in the answer
/// input when the ticket has an open question and on the actions otherwise.
fn open_selected(state: State) -> Action {
  // An empty list has nothing to open, and Enter on it does nothing.
  case selected_ticket(state) {
    None -> Continue(state)
    Some(found) -> {
      // Typing goes to the answer only when there is a question to answer, so
      // a letter pressed on any other ticket is an action and not an answer.
      let focus = case found.question {
        Some(_) -> Answering
        None -> Acting
      }

      let page = Reading(ticket: found.id, focus:, draft: "")
      Open(State(..state, page:, detail: None, notice: ""), found.id)
    }
  }
}

/// Keys on a ticket's page.
fn reading(
  key: keys.Key,
  state: State,
  ticket: String,
  focus: Focus,
  draft: String,
) -> Action {
  case key, focus {
    keys.Tab, Answering ->
      Continue(State(..state, page: Reading(ticket:, focus: Acting, draft:)))
    keys.Tab, Acting ->
      Continue(State(..state, page: Reading(ticket:, focus: Answering, draft:)))
    keys.Escape, Answering if draft != "" ->
      Continue(State(..state, page: Reading(ticket:, focus:, draft: "")))
    keys.Escape, _ ->
      Continue(State(..state, page: Listing, detail: None, notice: ""))
    _, Answering -> answering(key, state, ticket, draft)
    _, Acting -> acting(key, state, ticket)
  }
}

/// Keys while the answer input has the keyboard.
fn answering(
  key: keys.Key,
  state: State,
  ticket: String,
  draft: String,
) -> Action {
  // Printable keys edit the draft, and Enter sends it. Everything else is
  // ignored, so no key can be read as a command while an answer is typed.
  case key {
    keys.Enter -> send(state, ticket, draft)
    keys.Backspace -> drafting(state, ticket, string.drop_end(draft, 1))
    keys.Ctrl("u") -> drafting(state, ticket, "")
    keys.Char(character) -> {
      let next = draft <> text_hygiene.single_line(character)

      // A draft past the limit stops growing rather than being cut, so what
      // the person sees is what would be sent.
      case string.byte_size(next) <= draft_limit {
        True -> drafting(state, ticket, next)
        False -> Continue(state)
      }
    }
    _ -> Continue(state)
  }
}

/// The screen with the answer input holding `draft`.
fn drafting(state: State, ticket: String, draft: String) -> Action {
  Continue(State(..state, page: Reading(ticket:, focus: Answering, draft:)))
}

/// Sends the draft as the answer to the ticket's open question. An empty
/// draft, or a ticket with no open question, sends nothing.
fn send(state: State, ticket: String, draft: String) -> Action {
  case string.trim(draft), current(state, ticket) {
    "", _ | _, None -> Continue(state)
    text, Some(found) ->
      case found.question {
        Some(question) -> Send(state, ticket, question.seq, text)
        None ->
          Continue(State(..state, notice: "This ticket has no open question."))
      }
  }
}

/// Keys while the actions have the keyboard.
fn acting(key: keys.Key, state: State, ticket: String) -> Action {
  case key, current(state, ticket) {
    keys.Char("o"), Some(found) | keys.Enter, Some(found) ->
      case found.session {
        Some(session) -> Worker(session)
        None ->
          Continue(State(..state, notice: "No worker session is bound yet."))
      }
    keys.Char("c"), Some(found) ->
      case board.offers(found, board.CanClose) {
        True -> Accept(state, ticket)
        False ->
          Continue(State(..state, notice: "That ticket cannot be closed now."))
      }
    keys.Char("t"), Some(found) ->
      case board.offers(found, board.CanRetry) {
        True -> Retry(state, ticket)
        False ->
          Continue(State(..state, notice: "That ticket cannot be retried now."))
      }
    keys.Char("k"), Some(found) ->
      case board.offers(found, board.CanRecheck) {
        True -> Recheck(state, ticket)
        False ->
          Continue(
            State(
              ..state,
              notice: "That ticket has no failed check to run again.",
            ),
          )
      }
    keys.Char("P"), Some(found) ->
      case board.offers(found, board.CanPublish) {
        True -> Publish(state, ticket)
        False ->
          Continue(
            State(..state, notice: "That ticket has no commit to publish."),
          )
      }
    keys.Char("L"), Some(found) ->
      case board.offers(found, board.CanLand) {
        True -> Land(state, ticket)
        False ->
          Continue(State(..state, notice: "That ticket has no commit to land."))
      }
    keys.Char("x"), Some(found) ->
      case board.offers(found, board.CanStop) {
        True -> Stop(state, ticket)
        False ->
          Continue(State(..state, notice: "That ticket cannot be stopped now."))
      }
    _, _ -> Continue(state)
  }
}

/// The ticket the page is on, from the ticket read when it has answered and
/// from the board before that.
fn current(state: State, ticket: String) -> Option(board.Ticket) {
  case state.detail {
    Some(detail) if detail.ticket.id == ticket -> Some(detail.ticket)
    Some(_) | None ->
      case state.board {
        Some(held) ->
          list.find(held.tickets, fn(each) { each.id == ticket })
          |> option.from_result
        None -> None
      }
  }
}

fn other_scope(scope: Scope) -> Scope {
  case scope {
    NeedsYou -> Everything
    Everything -> NeedsYou
  }
}

/// The index of the ticket with this id in the visible rows, or the nearest
/// row that still exists.
fn reselect(state: State, highlighted: Option(String)) -> Int {
  let rows = visible(state)

  // The highlighted id is looked up in the new rows; a ticket that has left
  // the board leaves the highlight at the nearest row that remains.
  let found = case highlighted {
    Some(id) ->
      list.index_map(rows, fn(each, index) { #(each.id, index) })
      |> list.key_find(id)
    None -> Error(Nil)
  }

  result.lazy_unwrap(found, fn() {
    int.min(state.selected, int.max(0, list.length(rows) - 1))
  })
}

// --- drawing -----------------------------------------------------------------

/// Draws the screen over the conversation.
///
/// ## Examples
///
/// ```gleam
/// // project_screen.render(buf, screen, state, now_ms)
/// ```
pub fn render(
  buf: buffer.Buffer,
  screen: Rect,
  state: State,
  now_ms: Int,
) -> buffer.Buffer {
  let #(area, body, footer) = areas(screen)
  let lines = page_lines(state, body.size.width, body.size.height, now_ms)

  buf
  |> buffer.clear(screen)
  |> buffer.set_style(area, theme.overlay_plain())
  |> block.render(area, frame(title(state)))
  |> paragraph.render_styled(body, lines)
  |> paragraph.render_styled(footer, [
    span.line_new([]),
    help_line(state, body.size.width),
  ])
}

/// The border the screen is drawn in.
fn frame(title: String) -> block.Block {
  block.block_new()
  |> block.with_border(block.Rounded)
  |> block.with_colors(theme.signal, theme.graphite)
  |> block.with_bg_fill
  |> block.with_title_styled(
    [span.span_styled(title, theme.overlay_signal())],
    block.Top,
  )
  |> block.with_padding(1, 0, 1, 1)
}

/// Where the screen's parts go: the whole of it, the page, and the hints.
fn areas(screen: Rect) -> #(Rect, Rect, Rect) {
  let width = int.max(1, int.min(100, screen.size.width - 4))
  let area =
    geometry.centered_rect(width, int.max(1, screen.size.height - 4), screen)
  let inside = block.inner(area, frame(""))
  let body_height = int.max(0, inside.size.height - 2)

  // The hints take the last two rows inside the border, one of them blank.
  let body =
    geometry.rect_new(
      inside.position.x,
      inside.position.y,
      inside.size.width,
      body_height,
    )
  let footer =
    geometry.rect_new(
      inside.position.x,
      inside.position.y + body_height,
      inside.size.width,
      2,
    )

  #(area, body, footer)
}

/// The lines of the page that fit. The conversation decides for itself what fits,
/// because its input stays in place while the rest scrolls.
fn page_lines(
  state: State,
  width: Int,
  height: Int,
  now_ms: Int,
) -> List(span.Line) {
  case state.page {
    Talking ->
      project_talk.resized(state.talk, width, height)
      |> project_talk.rows(state.notice, now_ms)
      |> project_rows.lines
    Listing
    | Reading(..)
    | Labelling(..)
    | Confirming(..)
    | Replying(..)
    | Details -> body_lines(state, width, now_ms) |> project_rows.window(height)
  }
}

/// The title, which says which project and whether it is a ticket.
fn title(state: State) -> String {
  case state.page {
    Listing -> " PROJECT · Esc back "
    Reading(..) -> " PROJECT · ticket · Esc back "
    Labelling(..) -> " PROJECT · label · Esc back "
    Confirming(..) -> " PROJECT · live verdict · Esc cancel "
    Replying(..) -> " PROJECT · replies · Esc back "
    Details -> " " <> project_name(state) <> " · details "
    Talking -> " " <> project_name(state) <> " · conversation · Esc back "
  }
}

/// What the project is called, once its record has been read.
fn project_name(state: State) -> String {
  case state.details.place {
    Some(place) ->
      text.truncate(text_hygiene.single_line(place.name), title_width, "…")
    None -> "PROJECT"
  }
}

/// The lines of the current page.
fn body_lines(state: State, width: Int, now_ms: Int) -> List(Row) {
  case state.page {
    Listing -> list_lines(state, width, now_ms)
    Reading(ticket:, focus:, draft:) ->
      ticket_lines(state, ticket, focus, draft, width, now_ms)
    Labelling(rule:, skipped:) -> labelling_lines(state, rule, skipped, width)
    Confirming(rule:, labelled:) ->
      confirming_lines(state, rule, labelled, width)
    Replying(skipped:) -> replying_lines(state, skipped, width)
    Details ->
      list.append(
        notice_lines(state, width),
        project_details.rows(state.details, width, now_ms),
      )

    // `page_lines` draws the conversation, which has to know the height.
    Talking -> []
  }
}

/// The page of waiting replies: how many there are and the whole text of one.
/// A stranger's message may have shaped it, so it is wrapped as plain text and
/// never cut.
fn replying_lines(state: State, skipped: Int, width: Int) -> List(Row) {
  let all = waiting(state)

  // Passing over the last reply leaves the page with nothing to rule on.
  let body = case list.first(list.drop(all, skipped)) {
    Error(Nil) -> [
      project_rows.plain("No other reply is waiting.", theme.overlay_quiet()),
    ]
    Ok(found) ->
      list.flatten([
        [
          project_rows.plain(
            text.truncate(
              int.to_string(skipped + 1)
                <> " of "
                <> int.to_string(list.length(all))
                <> " · "
                <> project_held.heading(found),
              width,
              "…",
            ),
            theme.overlay_signal(),
          ),
          project_rows.plain("", theme.overlay_plain()),
        ],
        project_rows.wrapped(
          text_hygiene.multiline(found.text),
          theme.overlay_plain(),
          width,
        ),
        [
          project_rows.plain("", theme.overlay_plain()),
          ..project_rows.wrapped(
            "The router wrote this. Sending it posts it on GitHub as you.",
            theme.overlay_quiet(),
            width,
          )
        ],
      ])
  }

  list.append(notice_lines(state, width), body)
}

/// The confirmation page for a live verdict. It states the labelled count and
/// the number of model calls the run will make, and names the one key that
/// starts it.
fn confirming_lines(
  state: State,
  rule: String,
  labelled: Int,
  width: Int,
) -> List(Row) {
  list.flatten([
    notice_lines(state, width),
    project_rows.wrapped(
      board.live_warning_words(rule),
      theme.overlay_signal(),
      width,
    ),
    project_rows.wrapped(
      board.live_count_words(labelled),
      theme.overlay_signal(),
      width,
    ),
    [project_rows.plain("", theme.overlay_plain())],
    project_rows.wrapped(
      "The run is bounded to twenty minutes. Enter starts it. Esc cancels.",
      theme.overlay_plain(),
      width,
    ),
  ])
}

/// The rule's mode, verdict and live run as the board last read them, then the
/// keys that change them. A rule not on the board draws nothing.
fn rule_status_lines(state: State, rule: String, width: Int) -> List(Row) {
  // The status is drawn from the board, so a page opened before the first read
  // has none to show.
  let status = case rule_named(state, rule) {
    None -> []
    Some(found) ->
      list.flatten([
        [
          project_rows.plain(
            text.truncate(board.rule_words(found), width, "…"),
            theme.overlay_plain(),
          ),
        ],
        project_rows.wrapped("  " <> found.words, theme.overlay_quiet(), width),
        run_lines(found, width),
      ])
  }

  list.flatten([
    status,
    [
      project_rows.plain(
        text.truncate(
          "Mode: 0 off · 1 observe · 2 auto. Verdict: r replay · L live.",
          width,
          "…",
        ),
        theme.overlay_quiet(),
      ),
      project_rows.plain("", theme.overlay_plain()),
    ],
  ])
}

/// A rule's live run, when the daemon holds one: progress while it goes, then
/// the outcome in the daemon's words.
fn run_lines(each: board.Rule, width: Int) -> List(Row) {
  case each.run {
    None -> []
    Some(found) ->
      project_rows.wrapped(
        "  " <> board.run_words(found),
        theme.overlay_quiet(),
        width,
      )
  }
}

/// The labelling page: the rule and its count against what a verdict needs,
/// then the trigger to judge. Its text is external and is drawn as text.
fn labelling_lines(
  state: State,
  rule: String,
  skipped: Int,
  width: Int,
) -> List(Row) {
  let notice = notice_lines(state, width)

  // The count is unknown until the candidates have been read.
  let count = case state.labels {
    Some(found) ->
      int.to_string(found.labelled) <> " of " <> int.to_string(found.needed)
    None -> "?"
  }

  let heading = [
    project_rows.plain(
      text.truncate(
        "RULE " <> rule <> " · " <> count <> " LABELLED",
        width,
        "…",
      ),
      theme.overlay_signal(),
    ),
    project_rows.plain("", theme.overlay_plain()),
  ]

  // The page is reading, empty, or showing one trigger to judge.
  let body = case state.labels, shown_candidate(state, skipped) {
    None, _ -> [
      project_rows.plain("Reading the triggers...", theme.overlay_quiet()),
    ]
    Some(_), None -> [
      project_rows.plain(
        "Nothing is waiting for a label. Run the verdict when enough are labelled.",
        theme.overlay_quiet(),
      ),
    ]
    Some(_), Some(found) ->
      list.flatten([
        [
          project_rows.plain(
            text.truncate(
              found.actor <> " · " <> recorded_words(found.recorded),
              width,
              "…",
            ),
            theme.overlay_quiet(),
          ),
        ],
        project_rows.wrapped(found.text, theme.overlay_plain(), width),
        [
          project_rows.plain("", theme.overlay_plain()),
          project_rows.plain(
            "Should the project have taken this on as work?",
            theme.overlay_signal(),
          ),
        ],
      ])
  }

  list.flatten([notice, heading, rule_status_lines(state, rule, width), body])
}

/// What the project did with a recorded trigger, in words.
fn recorded_words(recorded: String) -> String {
  case recorded {
    "took" -> "the project took it on"
    "declined" -> "the router ignored it"
    "not_asked" -> "it never reached the router"
    other -> text_hygiene.single_line(other)
  }
}

/// The board: a notice if there is one, then the groups, then one line for
/// everything that needs nobody.
fn list_lines(state: State, width: Int, now_ms: Int) -> List(Row) {
  let notice = notice_lines(state, width)

  // Before the first read answers there is nothing to count, so the screen
  // says it is reading and not that the project is empty.
  case state.board {
    None ->
      list.append(notice, [
        project_rows.plain("Reading the project...", theme.overlay_quiet()),
      ])
    Some(held) -> {
      let rows = groups_lines(state, width, now_ms)
      let health = [
        project_rows.plain("", theme.overlay_plain()),
        project_rows.plain(
          text.truncate(board.health_words(held), width, "…"),
          theme.overlay_quiet(),
        ),
      ]

      list.flatten([
        notice,
        reply_lines(held, width),
        rows,
        health,
        note_lines(held, width),
        overlap_lines(held.overlaps, width),
        unreadable_lines(held, width),
        would_lines(held, width),
        rule_lines(held, width),
      ])
    }
  }
}

/// That replies and proposed settings wait for the owner, over the tickets,
/// because nothing on a ticket says so.
fn reply_lines(held: board.Board, width: Int) -> List(Row) {
  let replies =
    project_held.summary(held.held)
    |> result.map(fn(words) { words <> " · w reads them" })

  // The settings are ruled on from a shell, where a long command can be read
  // whole.
  let settings =
    project_notebook.summary(held.proposals)
    |> result.map(fn(words) { words <> " · loom project proposals" })

  // The blank row stands under the lines and not in place of them.
  case result.values([replies, settings]) {
    [] -> []
    lines ->
      list.map(lines, fn(line) {
        project_rows.plain(
          text.truncate(line, width, "…"),
          theme.overlay_signal(),
        )
      })
      |> list.append([project_rows.plain("", theme.overlay_plain())])
  }
}

/// What each source said about itself, wrapped under the health line. A source
/// that cannot be read leaves the board with nothing to count, and without
/// this the line above would say only that nothing needs the owner.
fn note_lines(held: board.Board, width: Int) -> List(Row) {
  case held.notes {
    [] -> []
    notes -> [
      project_rows.plain("", theme.overlay_plain()),
      ..list.flat_map(notes, fn(each) {
        project_rows.wrapped(each, theme.overlay_signal(), width)
      })
    ]
  }
}

/// The open tickets that change the same files, each pair's titles and then what
/// it means for them. Only a pair that conflicts is drawn in the signal style:
/// one that merges cleanly is worth knowing and needs nothing done.
fn overlap_lines(found: board.Overlaps, width: Int) -> List(Row) {
  let pairs =
    list.flat_map(found.pairs, fn(each) {
      // Two that merge cleanly are only worth knowing about.
      let look = case each.merge {
        board.Conflicts -> theme.overlay_signal()
        board.MergesCleanly | board.MergeUnknown -> theme.overlay_quiet()
      }

      list.append(
        project_rows.wrapped(
          board.party_words(each.left)
            <> " and "
            <> board.party_words(each.right),
          theme.overlay_plain(),
          width,
        ),
        project_rows.wrapped("  " <> board.overlap_words(each), look, width),
      )
    })
  let gaps =
    list.flat_map(board.overlap_gaps(found), fn(each) {
      project_rows.wrapped(each, theme.overlay_quiet(), width)
    })

  // A project with nothing to report has no heading either.
  case list.append(pairs, gaps) {
    [] -> []
    rows -> [
      project_rows.plain("", theme.overlay_plain()),
      project_rows.plain(
        "SAME FILES (" <> int.to_string(found.total) <> ")",
        theme.overlay_quiet(),
      ),
      ..rows
    ]
  }
}

/// The configured rules, each with its mode and where its verdict stands, and
/// below each the daemon's sentence about what that verdict claims. A rule may
/// run on its own only after a passing verdict, so the owner reads this beside
/// what the rule would have done.
fn rule_lines(held: board.Board, width: Int) -> List(Row) {
  case held.rules {
    [] -> []
    rows -> [
      project_rows.plain("", theme.overlay_plain()),
      project_rows.plain(
        "RULES (l label, set a mode, run a verdict)",
        theme.overlay_quiet(),
      ),
      ..list.flat_map(rows, fn(each) {
        [
          project_rows.plain(
            text.truncate(board.rule_words(each), width, "…"),
            theme.overlay_plain(),
          ),
          ..list.append(
            project_rows.wrapped(
              "  " <> each.words,
              theme.overlay_quiet(),
              width,
            ),
            run_lines(each, width),
          )
        ]
      })
    ]
  }
}

/// What `observe` rules recorded as work they would have done, under one
/// heading, so the owner can judge a rule before it is allowed to act. The
/// address of each message is drawn as text, like a pull request's.
fn would_lines(held: board.Board, width: Int) -> List(Row) {
  case held.would {
    [] -> []
    rows -> [
      project_rows.plain("", theme.overlay_plain()),
      project_rows.plain(
        "WOULD HAVE DONE (" <> int.to_string(list.length(rows)) <> ")",
        theme.overlay_quiet(),
      ),
      ..list.flat_map(rows, fn(each) {
        [
          project_rows.plain(
            text.truncate(board.would_words(each), width, "…"),
            theme.overlay_plain(),
          ),
          ..case each.link {
            Some(link) -> [
              project_rows.plain(
                text.truncate("  " <> link, width, "…"),
                theme.overlay_quiet(),
              ),
            ]
            None -> []
          }
        ]
      })
    ]
  }
}

/// The visible tickets under a heading for each stage word.
fn groups_lines(state: State, width: Int, now_ms: Int) -> List(Row) {
  let rows = visible(state)
  let indexed = list.index_map(rows, fn(each, index) { #(each, index) })

  board.groups(rows)
  |> list.fold(#([], 0), fn(drawn, group) {
    let #(lines, offset) = drawn
    let count = list.length(group.tickets)
    let members = list.take(list.drop(indexed, offset), count)
    let heading =
      project_rows.Row(heading_line(group, width), project_rows.Unmarked)
    let each =
      list.map(members, fn(member) {
        ticket_row(
          member.0,
          project_rows.marked(member.1, state.selected),
          width,
          now_ms,
        )
      })

    #(list.append(lines, [heading, ..each]), offset + count)
  })
  |> fn(done) { done.0 }
}

/// A stage heading: the stage word and how many tickets are under it.
fn heading_line(group: board.Group, width: Int) -> span.Line {
  // Only a stage that needs the person is drawn in the signal style, so the
  // quiet stages of the wide list recede.
  let look = case group.needs {
    board.NeedsPerson -> theme.overlay_attention()
    board.NeedsNobody -> theme.overlay_quiet()
  }

  span.line_new([
    span.span_styled(
      text.truncate(
        string.uppercase(group.word)
          <> " ("
          <> int.to_string(list.length(group.tickets))
          <> ")",
        width,
        "…",
      ),
      look,
    ),
  ])
}

/// One ticket: a marker, its title, and its age.
fn ticket_row(
  ticket: board.Ticket,
  mark: project_rows.Mark,
  width: Int,
  now_ms: Int,
) -> Row {
  project_rows.choice(
    board.title_words(ticket),
    text.pad_left(board.age_words(ticket.opened_ms, now_ms), age_width),
    mark,
    width,
  )
}

/// A line saying how many rows the daemon sent that this client could not
/// address, when there were any.
fn unreadable_lines(held: board.Board, width: Int) -> List(Row) {
  case held.unreadable {
    0 -> []
    count -> [
      project_rows.plain(
        text.truncate(
          int.to_string(count) <> " tickets could not be read by this client.",
          width,
          "…",
        ),
        theme.overlay_quiet(),
      ),
    ]
  }
}

/// A ticket's page.
fn ticket_lines(
  state: State,
  ticket: String,
  focus: Focus,
  draft: String,
  width: Int,
  now_ms: Int,
) -> List(Row) {
  case current(state, ticket) {
    None ->
      list.append(notice_lines(state, width), [
        project_rows.plain(
          "This ticket is not on the board.",
          theme.overlay_quiet(),
        ),
      ])
    Some(found) ->
      list.flatten([
        notice_lines(state, width),
        head_lines(found, width, now_ms),
        check_lines(found, width, now_ms),
        question_lines(found, focus, draft, width),
        worker_lines(found, state, width),
        input_lines(state, ticket, width),
      ])
  }
}

/// The title, the stage, the age, and why the ticket was allowed.
fn head_lines(ticket: board.Ticket, width: Int, now_ms: Int) -> List(Row) {
  let facts =
    board.stage_word(ticket.stage)
    <> " · "
    <> board.opened_words(ticket.opened_ms, now_ms)
    <> " · "
    <> ticket.id

  list.flatten([
    [
      project_rows.plain(
        text.truncate(board.title_words(ticket), width, "…"),
        theme.overlay_current(),
      ),
    ],
    [
      project_rows.plain(
        text.truncate(facts, width, "…"),
        theme.overlay_quiet(),
      ),
    ],
    project_rows.wrapped(
      board.mandate_words(ticket.mandate),
      theme.overlay_plain(),
      width,
    ),
    [project_rows.plain("", theme.overlay_plain())],
  ])
}

/// The most lines of a check's output the page draws. The end of a build log
/// is where the failure is, so the tail is kept.
const check_output_lines = 14

/// What the check made of the latest commit and, for a failure, its output as
/// text. Each line of output is wrapped to the width and none is cut off: a
/// long line takes more rows, and a long output keeps its end and says how much
/// came before.
fn check_lines(ticket: board.Ticket, width: Int, now_ms: Int) -> List(Row) {
  // A ticket whose check has made nothing draws nothing.
  case ticket.check {
    None -> []
    Some(check) -> {
      // The output is drawn under the sentence when the daemon recorded it.
      let output = case check.output {
        Some(shown) -> output_lines(shown, width)
        None -> []
      }

      list.flatten([
        project_rows.wrapped(
          board.check_words(check, now_ms),
          check_appearance(check.outcome),
          width,
        ),
        output,
        [project_rows.plain("", theme.overlay_plain())],
      ])
    }
  }
}

/// A result that went well is drawn plainly, and anything else in the signal
/// style, so a failure is not mistaken for a pass at a glance.
fn check_appearance(outcome: board.CheckOutcome) -> style.Style {
  case outcome {
    board.CheckPassed | board.CheckOverridden -> theme.overlay_plain()
    board.CheckFailed
    | board.CheckUnfinished
    | board.CheckWaiting
    | board.CheckUnknown(_) -> theme.overlay_signal()
  }
}

/// The tail of a check's output, wrapped, with a line saying how much was left
/// out when the output is longer than the page draws.
fn output_lines(output: String, width: Int) -> List(Row) {
  let lines = string.split(output, "\n")
  let omitted = list.length(lines) - check_output_lines
  let kept = list.drop(lines, int.max(0, omitted))

  // A log longer than the page keeps its end and says how much came before.
  let note = case omitted > 0 {
    True -> [
      project_rows.plain(
        "  … " <> int.to_string(omitted) <> " earlier lines not shown",
        theme.overlay_quiet(),
      ),
    ]
    False -> []
  }

  list.append(
    note,
    project_rows.wrapped(
      indented(string.join(kept, "\n")),
      theme.overlay_quiet(),
      width,
    ),
  )
}

/// The worker's question and the answer input. A ticket with no open question
/// says so and draws no input.
fn question_lines(
  ticket: board.Ticket,
  focus: Focus,
  draft: String,
  width: Int,
) -> List(Row) {
  // The answer input exists only for a ticket with an open question, because
  // the daemon refuses an answer that echoes no question's sequence number.
  case ticket.question {
    None -> [
      project_rows.plain("No open question.", theme.overlay_quiet()),
      project_rows.plain("", theme.overlay_plain()),
    ]
    Some(question) -> {
      // The cursor shows where typing goes, and is absent while the keyboard
      // is on the actions.
      let cursor = case focus {
        Answering -> "▏"
        Acting -> ""
      }

      // Options are shown as a hint; the answer is still free text.
      let options = case question.options {
        [] -> []
        found ->
          project_rows.wrapped(
            "Options: " <> string.join(found, " · "),
            theme.overlay_quiet(),
            width,
          )
      }

      list.flatten([
        [
          project_rows.plain(
            "QUESTION " <> int.to_string(question.seq),
            theme.overlay_signal(),
          ),
        ],
        project_rows.wrapped(question.text, theme.overlay_plain(), width),
        options,
        project_rows.wrapped(
          "Answer: " <> draft <> cursor,
          theme.overlay_current(),
          width,
        ),
        [project_rows.plain("", theme.overlay_plain())],
      ])
    }
  }
}

/// The worker's session, and the actions that apply to the ticket.
fn worker_lines(ticket: board.Ticket, state: State, width: Int) -> List(Row) {
  // The action is offered only when there is a session to open.
  let session = case ticket.session {
    Some(id) -> "Worker session " <> id <> " · o opens it"
    None -> "No worker session is bound yet."
  }

  // The machine is named only for a worker that is not on the daemon's own.
  let runs_on = case ticket.runs_on {
    Some(place) -> [
      project_rows.plain(
        text.truncate(board.runs_on_words(place), width, "…"),
        theme.overlay_quiet(),
      ),
    ]
    None -> []
  }

  // The pull request line appears once the host has opened one.
  let pull_request = case ticket.pull_request {
    Some(address) -> [
      project_rows.plain(
        text.truncate("Pull request " <> address, width, "…"),
        theme.overlay_quiet(),
      ),
    ]
    None -> []
  }

  // The branch line appears once the owner has landed the work.
  let landed = case ticket.landed {
    Some(found) -> [
      project_rows.plain(
        text.truncate(board.landed_words(found), width, "…"),
        theme.overlay_quiet(),
      ),
    ]
    None -> []
  }

  // The host's reason for a failed attempt, in its words, when the worker
  // never reported.
  let failure = case ticket.failure {
    Some(why) -> [
      project_rows.plain(
        text.truncate("Failed: " <> why, width, "…"),
        theme.overlay_signal(),
      ),
    ]
    None -> []
  }

  // Assignments come from the ticket read, and only a read for this ticket
  // counts; a read for a ticket the person left is not drawn here.
  let assignments = case state.detail {
    Some(detail) if detail.ticket.id == ticket.id ->
      assignment_lines(detail, width)
    Some(_) | None -> []
  }

  list.flatten([
    [
      project_rows.plain(
        text.truncate(session, width, "…"),
        theme.overlay_plain(),
      ),
    ],
    failure,
    runs_on,
    pull_request,
    landed,
    assignments,
    [project_rows.plain("", theme.overlay_plain())],
  ])
}

/// One line for the ticket's assignments, newest first.
fn assignment_lines(detail: board.Detail, width: Int) -> List(Row) {
  case detail.assignments {
    [] -> []
    found -> [
      project_rows.plain(
        text.truncate(
          "Assignments: "
            <> string.join(
            list.map(found, fn(each) {
              "#" <> int.to_string(each.seq) <> " " <> each.status
            }),
            ", ",
          ),
          width,
          "…",
        ),
        theme.overlay_quiet(),
      ),
    ]
  }
}

/// The messages the worker was given, newest last, each cut to two rows.
fn input_lines(state: State, ticket: String, width: Int) -> List(Row) {
  case state.detail {
    Some(detail) if detail.ticket.id == ticket ->
      case detail.inputs {
        [] -> []
        inputs -> {
          let shown =
            list.drop(inputs, int.max(0, list.length(inputs) - inputs_shown))

          [
            project_rows.plain("MESSAGES", theme.overlay_signal()),
            ..list.flat_map(shown, fn(each) { input_rows(each, width) })
          ]
        }
      }
    Some(_) | None -> []
  }
}

/// One message: who sent it and where it stands, then its text.
fn input_rows(input: board.Input, width: Int) -> List(Row) {
  let who =
    option.unwrap(input.actor, "someone")
    <> " via "
    <> option.unwrap(input.source, "a source")
    <> " · "
    <> board.delivery_words(input.delivery)

  // A message whose text the ledger does not hold says so, because an empty
  // line would read as an empty message.
  let body = case input.text {
    Some(found) ->
      clipped(project_rows.wrapped(
        indented(found),
        theme.overlay_plain(),
        width,
      ))
    None -> [
      project_rows.plain(
        "  (the text is not in the ledger)",
        theme.overlay_quiet(),
      ),
    ]
  }

  [
    project_rows.plain(text.truncate(who, width, "…"), theme.overlay_quiet()),
    ..body
  ]
}

/// The most lines of one message the page shows.
const message_lines = 2

/// The first lines of a message, and a line that says there is more when it was
/// cut. A message cut at its line limit with nothing after it reads as though
/// the sentence ended there.
fn clipped(lines: List(Row)) -> List(Row) {
  case list.length(lines) > message_lines {
    True ->
      list.append(list.take(lines, message_lines), [
        project_rows.plain("  …", theme.overlay_quiet()),
      ])
    False -> lines
  }
}

/// Text with two cells of indent on each of its lines.
fn indented(words: String) -> String {
  text_hygiene.multiline(words)
  |> string.split("\n")
  |> list.map(fn(line) { "  " <> line })
  |> string.join("\n")
}

/// The notice, when there is one.
fn notice_lines(state: State, width: Int) -> List(Row) {
  case state.notice {
    "" -> []
    words ->
      list.append(project_rows.wrapped(words, theme.overlay_signal(), width), [
        project_rows.plain("", theme.overlay_plain()),
      ])
  }
}

/// The key hints for the page.
fn help_line(state: State, width: Int) -> span.Line {
  // The hints are those of the page and of where the keyboard is, so the
  // person is never told a key that would do nothing.
  let words = case state.page {
    Listing ->
      "↑/↓ select · Enter open · a "
      <> case state.scope {
        NeedsYou -> "show all"
        Everything -> "needs you only"
      }
      <> " · t talk · w replies · i project · r refresh · Esc back"
    Labelling(..) ->
      "y take it on · n not · s pass · 0/1/2 mode · r/L verdict · Esc back"
    Confirming(..) -> "Enter start the live run · Esc cancel"
    Replying(..) -> "y send it · d drop it · s pass · Esc back"
    Details -> project_details.help(state.details)
    Talking -> project_talk.help()
    Reading(focus: Answering, ..) ->
      "type an answer · Enter send · Tab actions · Esc clear or back"
    Reading(focus: Acting, ..) ->
      "o worker · c close · t retry · k check again · P publish · L land · x stop · Tab answer · Esc back"
  }

  span.line_new([
    span.span_styled(text.truncate(words, width, "…"), theme.overlay_signal()),
  ])
}
