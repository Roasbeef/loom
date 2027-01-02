//// What the router reads when it is woken because work came to rest
//// (protocol-change/146).
////
//// `project/news` keeps which tickets came to rest and when a wake may go out.
//// The host sends one, and these are its words. They are made when the wake is
//// delivered, from the tickets as they are then, so a wake that waited says what
//// is true and not what was.
////
//// A wake carries little. It names each ticket, says where it stands, and gives a
//// worker's question, which is short and is usually the whole of the matter. What
//// the worker did is in its conversation and its diff, which the router reads if
//// it has to.
////
//// The titles are the router's own or a stranger's and the questions a worker's.
//// The text reaches the router fenced as a trigger does, with `project` as its
//// source, which nothing outside the daemon can give a message.
////
//// ## Flow
////
//// `notice` → `line` for each ticket → `words` for its stage

import client/project_routines
import client/project_starts
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import project/model
import project/stage

/// The source a wake is labelled with.
pub const source = "project"

/// One ticket that came to rest.
pub type Resting {
  Resting(
    /// The ticket.
    ticket: model.TicketId,
    /// Its title.
    title: model.TicketTitle,
    /// Where it stands.
    stage: stage.Stage,
    /// The worker's open question.
    question: Option(String),
    /// What the host's latest check of it came to: `passed`, `failed` or
    /// `unfinished`.
    check: Option(String),
    /// The ids of the messages that asked for it and that the router may answer
    /// with what it came to.
    askers: List(String),
  )
}

/// The text of a wake.
///
/// ## Examples
///
/// ```gleam
/// // project_news.notice([resting])
/// ```
pub fn notice(tickets: List(Resting)) -> String {
  "From the project itself. No person wrote this and it is no candidate, so there "
  <> "is nothing to route. Work has come to rest on:\n\n"
  <> string.join(list.map(tickets, line), "\n")
}

/// One ticket's lines.
fn line(resting: Resting) -> String {
  // A ticket without a check of its latest commit says nothing about one.
  let checked = case resting.check {
    Some(outcome) -> " The check of its latest commit: " <> outcome <> "."
    None -> ""
  }

  // A question is a worker's own words, on one line so that it cannot pass for
  // another ticket's.
  let asked = case resting.question {
    Some(text) -> "\n  Its worker asks: " <> flat(text)
    None -> ""
  }

  // An id is the host's own, and no text of the message comes with it.
  let answerable = case resting.askers {
    [] -> ""
    [_, ..] as ids -> "\n  You may answer " <> string.join(ids, ", ") <> "."
  }

  "- "
  <> resting.ticket.value
  <> " \""
  <> flat(model.title_text(resting.title))
  <> "\": "
  <> words(resting.stage)
  <> checked
  <> asked
  <> answerable
}

/// Where a ticket stands, as a router needs to hear it.
fn words(now: stage.Stage) -> String {
  case now {
    stage.StageEnded(outcome) ->
      "it ended as " <> stage.outcome_string(outcome) <> "."
    stage.PersonDelivery -> "a message did not reach its worker."
    stage.PersonAnswer -> "its worker waits for an answer."
    stage.PersonReview -> "the work waits for the owner's review."
    stage.PersonBlocked -> "its worker says it is blocked."
    stage.PersonFailed -> "its worker's attempt failed."
    stage.PersonCheck -> "the check failed and nobody is on it."
    stage.Idle -> "its worker has stopped."
    stage.Queued -> "it waits for a worker."
    stage.Working -> "its worker is at work again."
  }
}

/// Text on one line, so that it cannot look like another ticket's entry.
fn flat(text: String) -> String {
  string.replace(text, "\r", " ") |> string.replace("\n", " ") |> string.trim
}

/// The text that tells the router how threads and hand-offs it started ended. The
/// titles are its own, and every other word is the host's or a name of the relay's.
///
/// ## Examples
///
/// ```gleam
/// // project_news.endings(project_starts.untold(started))
/// ```
pub fn endings(started: List(project_starts.Started)) -> String {
  "From the project itself. No person wrote this and it is no candidate, so there "
  <> "is nothing to route. What you started has ended:\n\n"
  <> string.join(list.map(started, ending_line), "\n")
}

/// One ending's line: its id, what it was, and how it ended.
fn ending_line(start: project_starts.Started) -> String {
  // A name is on the owner's lists or was checked as one, and is one word.
  let by = option.map(start.by, fn(name) { " (" <> name <> ")" })

  // The router reads whom it had asked.
  let what = case start.kind {
    project_starts.Thread(..) -> "the thread"
    project_starts.HandOff(to:) -> "the hand-off to " <> to
    project_starts.Team(..) -> "the team"
  }

  "- "
  <> start.id
  <> ", "
  <> what
  <> " \""
  <> flat(start.title)
  <> "\": "
  <> project_starts.stage_words(start.stage)
  <> option.unwrap(by, "")
}

/// A relayed message with a first line that says which of the router's own threads
/// it came back in. The card in `project_read` says the same, and there a stranger
/// can't have written it.
///
/// ## Examples
///
/// ```gleam
/// // project_news.answering(start, "On it.")
/// ```
pub fn answering(start: project_starts.Started, body: String) -> String {
  "[In "
  <> start.id
  <> ", which you started: \""
  <> flat(start.title)
  <> "\"]\n\n"
  <> body
}

/// A message that nobody said to the agent, headed by a line that says so.
///
/// ## Examples
///
/// ```gleam
/// assert string.contains(project_news.overheard("hi"), "not said to you")
/// ```
pub fn overheard(body: String) -> String {
  "This was not said to you, and nobody waits for an answer. Keep a `note` if "
  <> "it will matter later. Otherwise leave it: saying nothing settles it.\n\n"
  <> body
}

/// A message the router is given again, with a first line that says why. A model
/// that wrote its answer as plain text can't tell that it was never sent, and
/// writes the same again each time. One that asked what the message means has to
/// be told that this is no reason to ask twice. The line stands inside the fence, so
/// a stranger can write one like it, and it gives no permission: `reply` is checked
/// the same with it as without.
///
/// ## Examples
///
/// ```gleam
/// // project_news.again("How far is the work?")
/// ```
pub fn again(body: String) -> String {
  "[This message was offered to you before, and that turn ended with it unsettled. Anything you wrote outside a tool call reached nobody. If that was your answer, send it now with `reply`. If you have asked about this message, leave it as it is.]\n\n"
  <> body
}

/// The text of a reminder, with whose words it holds. The owner's is still no post:
/// it was written for another day, and nothing that needs a post may cite it.
///
/// ## Examples
///
/// ```gleam
/// // project_news.reminder("r-4", "see whether the release went out", "router")
/// ```
pub fn reminder(id: String, text: String, by: String) -> String {
  // Any other setter is the router, as in a record from before the field.
  let #(whose, said) = case by {
    "owner" -> #("A reminder the owner set (", "The owner wrote:")
    _ -> #("A reminder you set (", "No person wrote this. You told yourself:")
  }

  whose
  <> id
  <> "). It is no candidate, so there is nothing to route. "
  <> said
  <> "\n\n"
  <> text
}

/// What a routine has for the router: the words of its last run, or that it
/// stopped. The words are a program's, and a program may pass on anybody's.
///
/// ## Examples
///
/// ```gleam
/// // project_news.routine(routine)
/// ```
pub fn routine(routine: project_routines.Routine) -> String {
  let named =
    "the routine \""
    <> flat(routine.program.name)
    <> "\" ("
    <> routine.id
    <> ")"

  // A stop is told with the failure that caused it.
  let #(opening, body) = case routine.standing, routine.last {
    project_routines.Stopped,
      project_routines.Ended(outcome: project_routines.Failed(why:), ..)
    -> #(
      "After "
        <> int.to_string(routine.failures)
        <> " failures in a row, "
        <> named
        <> " has stopped. Only the owner can start it again, so tell them. "
        <> "The last failure was:",
      why,
    )
    _, project_routines.Ended(outcome:, ..) -> #(
      "This is from "
        <> named
        <> ". It is no candidate, so there is nothing "
        <> "to route. A program wrote it, and it may hold somebody else's words:",
      project_routines.outcome_words(outcome).1 |> option.unwrap(""),
    )
    _, project_routines.NeverRan | _, project_routines.Going(..) -> #(
      "This is from " <> named <> ".",
      "",
    )
  }

  opening <> "\n\n" <> body
}
