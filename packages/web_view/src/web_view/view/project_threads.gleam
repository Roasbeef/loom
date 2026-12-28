//// The side column's Threads tab: the project's tickets, grouped by whose move
//// it is, each a row of two lines: its title, and where it stands.
////
//// The stages are the daemon's (`session_view/project_board`). The page only
//// sorts them into four groups a person thinks in: waiting on you, working,
//// queued or idle, and ended. What waits on the owner comes first, then the
//// work in hand, and the ended tickets fold away. A title, a question and a
//// failure are words a worker or a stranger wrote, so they are text nodes.
////
//// ## Flow
////
//// `view` → `group` → `row` → `status_words`

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import lustre/attribute
import lustre/element.{type Element}
import lustre/element/html
import lustre/event
import session_view/project_board as board

/// What the tab is given to draw.
pub type Offer(message) {
  Offer(
    /// The project's board, or none when it could not be read.
    board: Option(board.Board),
    /// The time of the last read, which ages count from.
    now: Int,
    /// The ticket whose pane is open, if any.
    selected: Option(String),
    /// The worker's label for a ticket, when it is worth showing.
    worker: fn(board.Ticket) -> Option(String),
    /// The message a row sends, given the ticket's id.
    choose: fn(String) -> message,
    /// What waits on the owner that is not a ticket: the router's replies and
    /// proposals, drawn by the page, above the tickets.
    waiting: List(Element(message)),
    /// What the tickets have in common, drawn under them: the files two of them
    /// change.
    notes: List(Element(message)),
  )
}

/// Which of the page's four groups a stage belongs to.
type Move {
  YourMove

  /// The owner reads it.
  Reviewing
  InHand
  Resting
  Over
}

/// The tab.
///
/// ## Examples
///
/// ```gleam
/// // project_threads.view(offer)
/// ```
pub fn view(offer: Offer(message)) -> Element(message) {
  // An unread board has no tickets to order.
  let tickets = case offer.board {
    Some(held) -> board.ordered(held.tickets)
    None -> []
  }

  // Each group keeps the daemon's order within it.
  let of = fn(move) {
    list.filter(tickets, fn(each) { move_of(each.stage) == move })
  }

  // Unread and empty are different things to say.
  let empty = case offer.board, tickets, offer.waiting {
    None, _, _ -> said("This project's board could not be read.")
    Some(_), [], [] ->
      said("No thread yet. Ask the project for work and one opens here.")
    Some(_), _, _ -> element.none()
  }

  html.div([attribute.class("threads")], [
    empty,
    group(
      offer,
      "Waiting on you",
      "threads-you",
      list.length(of(YourMove)) + list.length(offer.waiting),
      offer.waiting,
      of(YourMove),
    ),
    group(
      offer,
      "Ready for review",
      "threads-review",
      list.length(of(Reviewing)),
      [],
      of(Reviewing),
    ),
    group(
      offer,
      "Working",
      "threads-working",
      list.length(of(InHand)),
      [],
      of(InHand),
    ),
    group(
      offer,
      "Queued and idle",
      "threads-resting",
      list.length(of(Resting)),
      [],
      of(Resting),
    ),
    ended(offer, of(Over)),
    ..list.append(offer.notes, shown_of(offer.board))
  ])
}

/// A quiet sentence.
fn said(words: String) -> Element(message) {
  html.p([attribute.class("threads-empty")], [html.text(words)])
}

/// Whether a stage is one the owner reads rather than answers: the inbox lists
/// these under "To review".
///
/// ## Examples
///
/// ```gleam
/// assert project_threads.is_review(board.PersonReview)
/// ```
pub fn is_review(stage: board.Stage) -> Bool {
  case stage {
    board.PersonReview | board.PersonCheck -> True
    board.PersonDelivery
    | board.PersonAnswer
    | board.PersonBlocked
    | board.PersonFailed
    | board.Queued
    | board.Idle
    | board.Working
    | board.Ended(_)
    | board.UnknownStage(_) -> False
  }
}

/// Which group a stage is in.
fn move_of(stage: board.Stage) -> Move {
  case board.attention(stage), stage {
    board.NeedsPerson, _ ->
      case is_review(stage) {
        True -> Reviewing
        False -> YourMove
      }
    board.NeedsNobody, board.Working -> InHand
    board.NeedsNobody, board.Ended(_) -> Over
    board.NeedsNobody, _ -> Resting
  }
}

/// A heading with its count, over the extra cards and the rows. A group with
/// nothing draws nothing.
fn group(
  offer: Offer(message),
  title: String,
  class: String,
  count: Int,
  extra: List(Element(message)),
  tickets: List(board.Ticket),
) -> Element(message) {
  case count {
    0 -> element.none()
    _ ->
      html.section(
        [attribute.class("threads-group"), attribute.class(class)],
        list.flatten([
          [
            html.h3([attribute.class("threads-head")], [
              html.text(title <> " · " <> int.to_string(count)),
            ]),
          ],
          extra,
          list.map(tickets, row(offer, _)),
        ]),
      )
  }
}

/// The ended tickets, folded so the list is about what is still open.
fn ended(
  offer: Offer(message),
  tickets: List(board.Ticket),
) -> Element(message) {
  case tickets {
    [] -> element.none()
    _ ->
      html.details(
        [attribute.class("threads-group threads-ended")],
        list.flatten([
          [
            html.summary([attribute.class("threads-head")], [
              html.text("Ended · " <> int.to_string(list.length(tickets))),
            ]),
          ],
          list.map(tickets, row(offer, _)),
        ]),
      )
  }
}

/// One ticket: its title and age, and a line saying where it stands.
fn row(offer: Offer(message), each: board.Ticket) -> Element(message) {
  // The open ticket's row is marked.
  let selection = case offer.selected == Some(each.id) {
    True -> attribute.class("thread-selected")
    False -> attribute.none()
  }

  html.button(
    [
      attribute.type_("button"),
      attribute.class("thread"),
      selection,
      event.on_click(offer.choose(each.id)),
    ],
    [
      html.span([attribute.class(dot_class(each.stage))], []),
      html.span([attribute.class("thread-title")], [
        html.text(board.title_words(each)),
      ]),
      html.span([attribute.class("thread-age")], [
        html.text(case each.opened_ms {
          Some(_) -> board.age_words(each.opened_ms, offer.now)
          None -> ""
        }),
      ]),
      html.span([attribute.class("thread-status")], [
        html.text(status_words(each, offer.worker(each))),
      ]),
    ],
  )
}

/// Where a ticket stands, in one line.
///
/// ## Examples
///
/// ```gleam
/// // project_threads.status_words(ticket, None)
/// ```
pub fn status_words(each: board.Ticket, worker: Option(String)) -> String {
  // The stage picks the sentence; a question or a failure fills it in.
  let base = case each.stage, each.question {
    board.PersonAnswer, Some(question) -> "Asks: " <> question.text
    board.PersonAnswer, None -> "The worker asked a question"
    board.PersonReview, _ -> "Ready for your review"
    board.PersonCheck, _ -> "The check failed"
    board.PersonBlocked, _ -> "The worker is blocked"
    board.PersonFailed, _ ->
      option.unwrap(each.failure, "The worker reported failure")
    board.PersonDelivery, _ -> "A message never reached the worker"
    board.Queued, _ -> "Waiting for a free worker"
    board.Idle, _ -> "Idle"
    board.Working, _ -> "Working"
    board.Ended(outcome), _ -> "Ended: " <> outcome
    board.UnknownStage(_), _ -> board.stage_word(each.stage)
  }

  // A pull request and a named worker add a word each.
  let published = case each.pull_request {
    Some(_) -> " · pull request open"
    None -> ""
  }

  // A ticket nobody holds names nobody.
  let by = case worker {
    Some(name) -> " · " <> name
    None -> ""
  }

  base <> published <> by
}

/// The dot's class, by the group the stage is in.
fn dot_class(stage: board.Stage) -> String {
  case move_of(stage) {
    YourMove -> "thread-dot thread-dot-you"
    Reviewing -> "thread-dot thread-dot-review"
    InHand -> "thread-dot thread-dot-working"
    Resting -> "thread-dot thread-dot-rest"
    Over -> "thread-dot thread-dot-done"
  }
}

/// "Showing N of M" when the board holds more than it shows.
fn shown_of(held: Option(board.Board)) -> List(Element(message)) {
  // An unread board has no count to give.
  case held {
    Some(held) -> {
      let shown = list.length(held.tickets)

      // Said only when the board left tickets out.
      case held.total > shown {
        True -> [
          said(
            "Showing "
            <> int.to_string(shown)
            <> " of "
            <> int.to_string(held.total)
            <> " tickets. The ones that need you come first.",
          ),
        ]
        False -> []
      }
    }
    None -> []
  }
}
