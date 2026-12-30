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
import gleam/string
import lustre/attribute
import lustre/element.{type Element}
import lustre/element/html
import lustre/event
import session_view/project_board as board
import web_view/project_cards
import web_view/view/mark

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
    /// The files the threads saved last, drawn above the groups.
    recent: Element(message),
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

  // The heading over what waits is the screen's one count.
  let waiting = list.length(of(YourMove)) + list.length(offer.waiting)
  let waiting_title = "Waiting on you · " <> int.to_string(waiting)

  html.div([attribute.class("threads")], [
    offer.recent,
    empty,
    group(
      offer,
      waiting_title,
      "threads-you",
      waiting,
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

/// Which group a stage is in.
fn move_of(stage: board.Stage) -> Move {
  case board.attention(stage), stage {
    board.NeedsPerson, _ ->
      case project_cards.is_review(stage) {
        True -> Reviewing
        False -> YourMove
      }
    board.NeedsNobody, board.Working -> InHand
    board.NeedsNobody, board.Ended(_) -> Over
    board.NeedsNobody, _ -> Resting
  }
}

/// A heading over the extra cards and the rows. A group with nothing draws
/// nothing.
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
              html.text(title),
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
              html.text("Ended"),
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
      mark.view(mark_of(each.stage)),
      html.span([attribute.class("thread-title")], [
        html.text(board.title_words(each)),
      ]),
      html.span([attribute.class("thread-age")], [
        html.text(case each.opened_ms {
          Some(_) -> board.age_words(each.opened_ms, offer.now)
          None -> ""
        }),
      ]),
      case status_words(each, offer.worker(each)) {
        "" -> element.none()
        words ->
          html.span([attribute.class("thread-status")], [html.text(words)])
      },
    ],
  )
}

/// What a row says under its title, which is what the group's heading does not:
/// the question, the failure, how it ended, a pull request and a named worker.
/// Empty when there is nothing to add.
///
/// ## Examples
///
/// ```gleam
/// // project_threads.status_words(ticket, None)
/// ```
pub fn status_words(each: board.Ticket, worker: Option(String)) -> String {
  // The stage picks the sentence; a question or a failure fills it in. A stage
  // whose group already says it adds nothing.
  let base = case each.stage, each.question {
    board.PersonAnswer, Some(question) -> "Asks: " <> question.text
    board.PersonAnswer, None -> "The worker asked a question"
    board.PersonCheck, _ -> "The check failed"
    board.PersonBlocked, _ -> "The worker is blocked"
    board.PersonFailed, _ ->
      option.unwrap(each.failure, "The worker reported failure")
    board.PersonDelivery, _ -> "A message never reached the worker"
    board.Queued, _ -> "Waiting for a free worker"
    board.Ended(outcome), _ -> string.capitalise(outcome)
    board.UnknownStage(_), _ -> board.stage_word(each.stage)
    board.PersonReview, _ | board.Idle, _ | board.Working, _ -> ""
  }

  // A pull request and a named worker add a word each.
  let published = case each.pull_request {
    Some(_) -> "Pull request open"
    None -> ""
  }

  [base, published, option.unwrap(worker, "")]
  |> list.filter(fn(part) { part != "" })
  |> string.join(" · ")
}

/// The row's mark, by the group the stage is in. A reported failure is its own
/// shape.
fn mark_of(stage: board.Stage) -> mark.Mark {
  case stage, move_of(stage) {
    board.PersonFailed, _ -> mark.Failed
    _, YourMove -> mark.Needs
    _, Reviewing -> mark.Review
    _, InHand -> mark.Working
    _, Resting -> mark.Quiet
    _, Over -> mark.Ended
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
