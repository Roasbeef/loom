//// The rule behind a project ticket's thread on Home: which tickets are
//// threads, which controls a thread draws, what one confirm click guards, and
//// how the daemon's word on an act becomes the words the pane shows
//// (protocol-change/051, the addendum on project tickets on Home).
////
//// The module is pure. It imports no Lustre, calls no daemon and reads no
//// clock, so a test states every decision without drawing a page.
//// `web_view/view/ticket_thread` draws what this module decides, and
//// `web_view/home` holds the state in its model and performs the effects.
////
//// Three rules shape it.
////
//// - A control exists only for an action the daemon listed for that ticket
////   (`project_board.offers`). The stage is never read to decide one, because
////   the daemon lists actions from the engine's own rules and a stage this
////   client does not know, `person/check` among them, would otherwise get
////   none or the wrong ones. An action word the client does not know has no
////   control. The daemon lists `publish` only when the project lets the host
////   push, so a project that keeps publishing off draws no Publish button,
////   and no disabled one either.
//// - A thread is acted on only by a page that may operate. The page's
////   standing is the owner at the Operator ceiling, which the home already
////   derives for its other acts, and an observing page gets the thread with no
////   controls. A real observer's or member's page holds no projects capability
////   and so never reads a board; the observer-with-a-thread case is one a test
////   builds. The daemon checks the owner again at every press.
//// - Stop, Close and Publish cannot be undone, so each asks for one more click
////   on a button that names the act. Publish also leaves the machine: the
////   host pushes the branch and opens a pull request under the owner's
////   account. Retry, Recheck and Answer are sent at once: a retry asks for a
////   new worker, and an answer is a person's own words which the daemon
////   refuses if the question has moved on.
////
//// Every string in a ticket, its title, question, stage word and pull
//// request, is external text. The decoders have made them safe to draw, and
//// the view draws each as a text node and puts none in an attribute.
////
//// ## Flow
////
//// `waiting` → `controls` → `press` → `confirmed` → `settled`
////
//// 1. `waiting` picks the tickets that need a person out of the boards, in the
////    board's own order.
//// 2. `controls` says which controls the daemon's list and the page's standing
////    leave for one ticket.
//// 3. `press` takes a control: Close, Stop and Publish ask for confirmation,
////    and Retry, Recheck and Answer are sent.
//// 4. `confirmed` sends the act that was asked about, and `cancelled` takes the
////    question back.
//// 5. `settled` takes the daemon's word and makes the notice the pane shows.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import session_view/project_board.{type Detail, type Ticket} as board
import session_view/text_hygiene
import web_view/projects.{type Acted, type Loaded, Acted, Declined}

/// A ticket's address: its project's id and its own, both values the page took
/// from a board it holds. The browser never names one.
pub type Key {
  Key(
    /// The project's id.
    project: String,
    /// The ticket's id.
    ticket: String,
  )
}

/// What the page may do to a ticket.
pub type Standing {
  /// The page is the owner's and was minted to operate.
  Operating

  /// Any other page. It draws the thread and its question and no control.
  Watching
}

/// A ticket on a board that needs a person, with the address that opens it.
pub type Waiting {
  Waiting(
    /// Where the ticket lives.
    key: Key,
    /// The ticket as the board holds it.
    ticket: Ticket,
  )
}

/// One thing a person can do to a ticket from its thread.
pub type Control {
  /// Answer the worker's open question. The sequence number is the question's
  /// as the pane was drawn with it, and the daemon refuses an answer to any
  /// other.
  Answer(
    /// The question's sequence number.
    seq: Int,
  )

  /// Accept the work and close the ticket. The mandate stands.
  Close

  /// Ask for a new worker.
  Retry

  /// Run the check again on the commit it already judged. It changes nothing a
  /// person cannot ask for again, so it is sent at once.
  Recheck

  /// Publish the ticket's head: the host pushes its branch and opens a pull
  /// request, whatever the check said of it. It leaves the machine and cannot
  /// be taken back, so it waits for a second click.
  Publish

  /// Put the ticket's head on a branch of the owner's own repository. Nothing
  /// leaves the machine and no checked-out branch moves, so it is sent at once:
  /// a branch nobody wanted is deleted like any other.
  Land

  /// Withdraw the ticket's mandate.
  Stop
}

/// Whether a press waits for a second click.
pub type Confirm {
  /// Nothing is being asked about.
  Unasked

  /// The pane asks whether to go ahead with an act that cannot be undone.
  Asked(
    /// The act, `Close` or `Stop`.
    control: Control,
  )
}

/// Whether an act is with the daemon.
pub type Progress {
  /// Nothing is out.
  Resting

  /// An act is with the daemon, and a second press asks nothing.
  Sending
}

/// What the pane says about the last act.
pub type Notice {
  /// The daemon took it.
  Told(
    /// The page's words for it.
    words: String,
  )

  /// The daemon refused it.
  Refused(
    /// The words for the refusal, which are the daemon's code made into a
    /// sentence and nothing a person or a worker wrote.
    words: String,
  )
}

/// The thread the page has open.
pub type Opened {
  Opened(
    /// The ticket's address.
    key: Key,
    /// The last read of the ticket, once one has answered.
    detail: Option(Detail),
    /// Whether an act is out.
    progress: Progress,
    /// What the last act said, if one has run.
    notice: Option(Notice),
    /// The act the pane is asking about.
    confirm: Confirm,
    /// How many answers have been recorded. It keys the answer box so a
    /// recorded answer leaves an empty one.
    answered: Int,
  )
}

/// What a press asks of the page.
pub type Press {
  /// Draw the confirmation and send nothing.
  Confirming(opened: Opened)

  /// Send the act, with the opened thread marked as sending.
  Send(opened: Opened, control: Control)

  /// The press asks nothing: an act is already out, or there was nothing to
  /// confirm.
  Nothing
}

/// Which list of the inbox a waiting ticket sits in.
pub type Lane {
  /// The worker waits for an answer or a decision the person owes it: under
  /// "Needs you".
  Answering

  /// The work is finished and waits to be read, `person/review` or `person/check`:
  /// under "To review", as the final design draws a ticket whose check has run.
  Reviewing
}

/// The lane of a waiting ticket. A review or a check is read, and every other
/// stage that needs a person is a question or a failure the person answers.
///
/// ## Examples
///
/// ```gleam
/// assert ticket_rule.lane(waiting) == ticket_rule.Answering
/// ```
pub fn lane(waiting: Waiting) -> Lane {
  case waiting.ticket.stage {
    board.PersonReview | board.PersonCheck -> Reviewing
    board.PersonDelivery
    | board.PersonAnswer
    | board.PersonBlocked
    | board.PersonFailed
    | board.Queued
    | board.Idle
    | board.Working
    | board.Ended(_)
    | board.UnknownStage(_) -> Answering
  }
}

/// The waiting tickets that sit in `lane`, in the order given.
///
/// ## Examples
///
/// ```gleam
/// assert ticket_rule.in_lane([], ticket_rule.Reviewing) == []
/// ```
pub fn in_lane(waiting: List(Waiting), wanted: Lane) -> List(Waiting) {
  list.filter(waiting, fn(each) { lane(each) == wanted })
}

/// The key under which the page records that the person opened a ticket's
/// thread, for the row's filled and hollow dot.
///
/// ## Examples
///
/// ```gleam
/// assert ticket_rule.opened_key(ticket_rule.Key("p", "T-1")) == "ticket:p/T-1"
/// ```
pub fn opened_key(key: Key) -> String {
  "ticket:" <> key.project <> "/" <> key.ticket
}

/// The tickets that need a person, project by project in the order the page
/// holds them, and within a project in the board's order (stage urgency, then
/// newest). A project whose board did not decode has none.
///
/// ## Examples
///
/// ```gleam
/// assert ticket_rule.waiting([]) == []
/// ```
pub fn waiting(held: List(Loaded)) -> List(Waiting) {
  list.flat_map(held, fn(project) {
    case project.board {
      Some(found) ->
        list.map(board.needing(found), fn(ticket) {
          Waiting(key: Key(project: project.id, ticket: ticket.id), ticket:)
        })
      None -> []
    }
  })
}

/// The clause the inbox's headline adds for the tickets waiting on a person, or
/// nothing when there are none.
///
/// ## Examples
///
/// ```gleam
/// assert ticket_rule.waiting_words(2) == "2 tickets need you"
/// ```
pub fn waiting_words(count: Int) -> String {
  case count {
    0 -> ""
    1 -> "1 ticket needs you"
    many -> int.to_string(many) <> " tickets need you"
  }
}

/// The ticket the thread draws: the last read of it when one has answered,
/// which is newer than the board's row, and otherwise the board's row. Nothing
/// when neither holds it, which closes the pane.
///
/// ## Examples
///
/// ```gleam
/// // ticket_rule.current(opened, boards)
/// ```
pub fn current(opened: Opened, held: List(Loaded)) -> Option(Ticket) {
  case opened.detail {
    Some(read) -> Some(read.ticket)
    None ->
      projects.find(held, opened.key.project, opened.key.ticket)
      |> option.from_result
  }
}

/// The title a ticket's thread and row carry. A check that failed adds its own
/// failure to the ticket's title, with the classification the daemon reported and
/// the command that ran, because the failure is what the person has to judge and
/// the title is what tells one failed ticket from another; any other ticket keeps
/// the title its opening message gave.
///
/// ## Examples
///
/// ```gleam
/// // ticket_rule.headline(ticket) == "Fix lint · The check failed on the code: make lint"
/// ```
pub fn headline(ticket: Ticket) -> String {
  // Only a failed check at `person/check` is titled by its failure.
  case ticket.stage, ticket.check {
    board.PersonCheck, Some(found) ->
      board.title_words(ticket) <> " · " <> failure_words(found)
    board.PersonCheck, None
    | board.PersonDelivery, _
    | board.PersonAnswer, _
    | board.PersonReview, _
    | board.PersonBlocked, _
    | board.PersonFailed, _
    | board.Queued, _
    | board.Idle, _
    | board.Working, _
    | board.Ended(_), _
    | board.UnknownStage(_), _
    -> board.title_words(ticket)
  }
}

/// A failed check as a title: what it was about, by the cause the daemon
/// reported, and the command that ran when it recorded one.
fn failure_words(check: board.Check) -> String {
  // The cause the daemon reported decides what the failure is said to be about.
  let what = case check.cause {
    Some("test") -> "The check failed on the code"
    Some("environment") -> "The check could not run as written"
    Some(_) | None -> "The check failed"
  }

  // The command that ran follows, when the daemon recorded it.
  case check.command {
    Some(command) -> what <> ": " <> command
    None -> what
  }
}

/// What the meta line says of the worker and the failure, ahead of how long ago
/// the ticket opened: the state of the worker's session as the daemon's newest
/// assignment records it, and the classification of a failed check when the
/// daemon gave one. Nothing is said that the daemon did not report.
///
/// ## Examples
///
/// ```gleam
/// // ticket_rule.state_words(None, ticket) == "A worker session is bound."
/// ```
pub fn state_words(detail: Option(Detail), ticket: Ticket) -> String {
  // The detail holds the assignments newest first, and the ticket's own row
  // holds none.
  let newest = case detail {
    Some(read) -> list.first(read.assignments) |> option.from_result
    None -> None
  }

  // The newest assignment's status says what the worker's session is doing.
  let worker = case newest, ticket.session {
    Some(assigned), _ ->
      "The worker's session is " <> status_words(assigned.status) <> "."
    None, Some(_) -> "A worker session is bound."
    None, None -> "No worker session is bound yet."
  }

  // A failed check's classification follows what is said of the worker.
  case ticket.check {
    Some(found) -> worker <> classification(found)
    None -> worker
  }
}

/// The daemon's word for an assignment's status, as a phrase.
fn status_words(status: String) -> String {
  case status {
    "pending" -> "starting"
    "running" -> "running"
    "done/exited" -> "finished"
    "done/crashed" -> "crashed"
    other -> "reported as " <> other
  }
}

/// The classification of a failed check, as a sentence led by a space, or
/// nothing when the check did not fail or the daemon did not say.
fn classification(check: board.Check) -> String {
  case check.outcome, check.cause {
    board.CheckFailed, Some("test") -> " The failure is in the code."
    board.CheckFailed, Some("environment") ->
      " The failure is in the environment, not the code."
    board.CheckFailed, Some(_)
    | board.CheckFailed, None
    | board.CheckPassed, _
    | board.CheckOverridden, _
    | board.CheckUnfinished, _
    | board.CheckWaiting, _
    | board.CheckUnknown(_), _
    -> ""
  }
}

/// The controls a ticket's thread draws, in a fixed order: Answer, Close,
/// Retry, Recheck, Publish, Land, Stop. Each is there only when the daemon lists its
/// action for the ticket and the page may operate. Answer also needs the open
/// question whose number it carries. An action this client does not know has
/// none.
///
/// ## Examples
///
/// ```gleam
/// // ticket_rule.controls(ticket, ticket_rule.Watching) == []
/// ```
pub fn controls(ticket: Ticket, standing: Standing) -> List(Control) {
  case standing {
    Watching -> []
    Operating ->
      list.flatten([
        case board.offers(ticket, board.CanAnswer), ticket.question {
          True, Some(asked) -> [Answer(asked.seq)]
          True, None | False, _ -> []
        },
        offered(ticket, board.CanClose, Close),
        offered(ticket, board.CanRetry, Retry),
        offered(ticket, board.CanRecheck, Recheck),
        offered(ticket, board.CanPublish, Publish),
        offered(ticket, board.CanLand, Land),
        offered(ticket, board.CanStop, Stop),
      ])
  }
}

/// A control that the daemon lists for the ticket, as a one-element list.
fn offered(
  ticket: Ticket,
  wanted: board.Action,
  control: Control,
) -> List(Control) {
  case board.offers(ticket, wanted) {
    True -> [control]
    False -> []
  }
}

/// Whether a control is among those the ticket's thread draws now. A press is
/// honoured only when it is, so a press that was drawn for a ticket the next
/// read has since changed, or one a forged frame names, asks nothing.
///
/// ## Examples
///
/// ```gleam
/// // ticket_rule.allowed(ticket, ticket_rule.Operating, ticket_rule.Stop)
/// ```
pub fn allowed(ticket: Ticket, standing: Standing, control: Control) -> Bool {
  list.contains(controls(ticket, standing), control)
}

/// Opens a thread with nothing read, nothing asked and nothing said.
///
/// ## Examples
///
/// ```gleam
/// assert ticket_rule.open(ticket_rule.Key("p1", "t-a")).progress
///   == ticket_rule.Resting
/// ```
pub fn open(key: Key) -> Opened {
  Opened(
    key:,
    detail: None,
    progress: Resting,
    notice: None,
    confirm: Unasked,
    answered: 0,
  )
}

/// Takes a read of the ticket. A newer read replaces the older.
///
/// ## Examples
///
/// ```gleam
/// // ticket_rule.heard(opened, detail)
/// ```
pub fn heard(opened: Opened, detail: Detail) -> Opened {
  Opened(..opened, detail: Some(detail))
}

/// Takes a read of the ticket that could not be decoded: the pane says so and
/// keeps what it had.
///
/// ## Examples
///
/// ```gleam
/// assert ticket_rule.unreadable(ticket_rule.open(key)).notice
///   == Some(ticket_rule.Refused("This ticket could not be read."))
/// ```
pub fn unreadable(opened: Opened) -> Opened {
  Opened(
    ..opened,
    notice: Some(Refused(words: "This ticket could not be read.")),
  )
}

/// A press on a control. Close, Stop and Publish cannot be undone, so the first
/// press only asks: the pane then names the act on a button, and `confirmed`
/// sends it. A press on another of the three replaces the question. Retry,
/// Recheck and Answer are sent at once. Nothing is asked while an act is out.
///
/// ## Examples
///
/// ```gleam
/// // ticket_rule.press(opened, ticket_rule.Stop)
/// ```
pub fn press(opened: Opened, control: Control) -> Press {
  case opened.progress, control {
    Sending, _ -> Nothing
    Resting, Close | Resting, Stop | Resting, Publish ->
      Confirming(Opened(..opened, confirm: Asked(control), notice: None))
    Resting, Retry | Resting, Recheck | Resting, Land | Resting, Answer(_) ->
      Send(sending(opened), control)
  }
}

/// The press on the confirmation's button: sends the act that was asked
/// about. With nothing asked, or an act already out, it sends nothing.
///
/// ## Examples
///
/// ```gleam
/// assert ticket_rule.confirmed(ticket_rule.open(key)) == ticket_rule.Nothing
/// ```
pub fn confirmed(opened: Opened) -> Press {
  case opened.progress, opened.confirm {
    Resting, Asked(control) -> Send(sending(opened), control)
    Sending, _ | Resting, Unasked -> Nothing
  }
}

/// The press on the confirmation's "Keep": takes the question back and sends
/// nothing.
///
/// ## Examples
///
/// ```gleam
/// assert ticket_rule.cancelled(ticket_rule.open(key)).confirm
///   == ticket_rule.Unasked
/// ```
pub fn cancelled(opened: Opened) -> Opened {
  Opened(..opened, confirm: Unasked)
}

/// Drops a confirmation for an act the ticket no longer offers the page, which a
/// read of the ticket can bring about. The pane then draws the controls again
/// and a late press on the old confirmation finds nothing to confirm.
///
/// ## Examples
///
/// ```gleam
/// // ticket_rule.reconciled(opened, ticket_rule.Operating)
/// ```
pub fn reconciled(opened: Opened, standing: Standing) -> Opened {
  case opened.confirm, opened.detail {
    Asked(control), Some(read) ->
      case allowed(read.ticket, standing, control) {
        True -> opened
        False -> Opened(..opened, confirm: Unasked)
      }
    Asked(_), None | Unasked, _ -> opened
  }
}

/// Marks an act as out, clearing the confirmation and the last notice.
fn sending(opened: Opened) -> Opened {
  Opened(..opened, progress: Sending, confirm: Unasked, notice: None)
}

/// Takes the daemon's word on an act. Either way the daemon has judged it, so
/// the pane is ready again. A recorded answer counts toward the answer box's
/// key so the box is emptied, and a refused one leaves the box as typed.
///
/// ## Examples
///
/// ```gleam
/// // ticket_rule.settled(opened, ticket_rule.Close, ticket_rule.Acted)
/// ```
pub fn settled(opened: Opened, control: Control, outcome: Acted) -> Opened {
  case outcome, control {
    Acted, Answer(_) ->
      Opened(
        ..opened,
        progress: Resting,
        notice: Some(Told(done_words(control))),
        answered: opened.answered + 1,
      )
    Acted, Close
    | Acted, Retry
    | Acted, Recheck
    | Acted, Publish
    | Acted, Land
    | Acted, Stop
    ->
      Opened(
        ..opened,
        progress: Resting,
        notice: Some(Told(done_words(control))),
      )
    Declined(code:), _ ->
      Opened(
        ..opened,
        progress: Resting,
        notice: Some(Refused(refusal_words(control, code))),
      )
  }
}

/// The words for an act the project did not answer in time. The act was queued
/// and may still be recorded, so the person is told to read before trying again.
pub const unanswered_words =
  "The project did not answer in time. Reread the ticket before trying again; the act may still be recorded."

/// The words for an act the daemon recorded.
///
/// ## Examples
///
/// ```gleam
/// assert ticket_rule.done_words(ticket_rule.Close) == "Ticket closed."
/// ```
pub fn done_words(control: Control) -> String {
  case control {
    Answer(_) -> "Answer queued for the worker."
    Close -> "Ticket closed."
    Retry -> "A new worker was requested."
    Recheck -> "The check was asked to run again."
    Publish ->
      "Publish recorded. The host pushes the branch and opens a pull request if none is open; its address appears here once there is one."
    Land ->
      "The work is on a branch of your repository. Your checkout has not changed."
    Stop -> "Ticket stopped."
  }
}

/// The words for an act the daemon refused, given its error code. An answer
/// and a close are worded by the board's own rule, so the web and the terminal
/// say the same thing. A code this client has no sentence for is shown made
/// safe, because it is the daemon's text.
///
/// ## Examples
///
/// ```gleam
/// assert ticket_rule.refusal_words(ticket_rule.Stop, "not_found")
///   == "That ticket no longer exists."
/// ```
pub fn refusal_words(control: Control, code: String) -> String {
  case control, code {
    Answer(_), "unanswered" | Close, "unanswered" -> unanswered_words
    Answer(_), _ -> board.answer_refusal_words(code)
    Close, _ -> board.close_refusal_words(code)
    Retry, "not_found"
    | Recheck, "not_found"
    | Publish, "not_found"
    | Land, "not_found"
    | Stop, "not_found"
    -> "That ticket no longer exists."
    Retry, "forbidden" -> "Only the owner can retry a project's ticket."
    Recheck, "forbidden" -> "Only the owner can recheck a project's ticket."
    Publish, "forbidden" -> "Only the owner can publish a project's ticket."
    Land, "forbidden" -> "Only the owner can land a project's ticket."
    Stop, "forbidden" -> "Only the owner can stop a project's ticket."
    Retry, "unanswered"
    | Recheck, "unanswered"
    | Publish, "unanswered"
    | Land, "unanswered"
    | Stop, "unanswered"
    -> unanswered_words
    Recheck, "bad_request" ->
      "That ticket's check cannot be run again now: it has not failed or given no result at its head."
    Recheck, _ ->
      "The daemon refused the recheck ("
      <> text_hygiene.single_line(code)
      <> ")."
    Publish, "bad_request" ->
      "That ticket cannot be published now: the project keeps publishing off, the ticket has ended or has no commit, or the daemon could not record it."
    Publish, _ ->
      "The daemon refused the publish ("
      <> text_hygiene.single_line(code)
      <> ")."
    Land, "bad_request" ->
      "That ticket's work cannot be landed now: it has no commit, or its branch is checked out or holds commits the work does not build on. `loom project land` says which."
    Land, _ ->
      "The daemon refused the landing ("
      <> text_hygiene.single_line(code)
      <> ")."
    Retry, "bad_request" -> "That ticket cannot be retried now."
    Stop, "bad_request" ->
      "That ticket cannot be stopped: it has ended or was already stopped."
    Retry, _ ->
      "The daemon refused the retry (" <> text_hygiene.single_line(code) <> ")."
    Stop, _ ->
      "The daemon refused the stop (" <> text_hygiene.single_line(code) <> ")."
  }
}

/// The word a control's button carries.
///
/// ## Examples
///
/// ```gleam
/// assert ticket_rule.control_words(ticket_rule.Retry) == "Retry"
/// ```
pub fn control_words(control: Control) -> String {
  case control {
    Answer(_) -> "Send answer"
    Close -> "Close ticket"
    Retry -> "Retry"
    Recheck -> "Recheck"
    Publish -> "Publish"
    Land -> "Put on a branch"
    Stop -> "Stop"
  }
}

/// The question the confirmation asks, which names the act and says that it
/// cannot be undone.
///
/// ## Examples
///
/// ```gleam
/// assert ticket_rule.confirm_words(ticket_rule.Stop)
///   == "Stop this ticket? Its mandate is withdrawn and this cannot be undone."
/// ```
pub fn confirm_words(control: Control) -> String {
  case control {
    Stop ->
      "Stop this ticket? Its mandate is withdrawn and this cannot be undone."
    Close ->
      "Close this ticket? The work is accepted and the ticket ends; only a later message can resume it."
    Publish ->
      "Publish this ticket? Its branch is pushed and a pull request is opened under your account if none is open, whatever its check said. This cannot be undone."
    Answer(_) | Retry | Recheck | Land -> ""
  }
}

/// Whether the thread's open ticket is missing or older than its project's
/// board, so a read of it is due. A board that moved while the thread was open
/// costs a read, and a board that did not costs nothing.
///
/// ## Examples
///
/// ```gleam
/// assert ticket_rule.stale(ticket_rule.open(key), []) == True
/// ```
pub fn stale(opened: Opened, held: List(Loaded)) -> Bool {
  case opened.detail {
    None -> True
    Some(read) ->
      case list.find(held, fn(each) { each.id == opened.key.project }) {
        Ok(projects.Loaded(board: Some(found), ..)) ->
          read.revision < found.revision
        Ok(projects.Loaded(board: None, ..)) | Error(Nil) -> False
      }
  }
}
