//// The home page's first screen for an owner who has projects
//// (protocol-change/106, the addendum on the project-first home).
////
//// Each project is one row: a mark for where it stands, its name, and one line
//// saying what waits or what is running. The rows are ordered by need. The
//// screen holds no counts but the one on "Waiting", which leads to everything
//// that waits, and anything waiting outside a project's board has a row of its
//// own, so leading with projects hides nothing.
////
//// The page is drawn beneath `home.table_path`, which the owner's socket
//// already admits. Every word from the daemon is a text node.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import lustre/attribute
import lustre/element.{type Element}
import lustre/element/html
import lustre/element/keyed
import lustre/event
import session_view/project_board as board
import web_view/project_cards.{type Card}
import web_view/view/mark

/// What the screen draws and the messages its presses send.
pub type Offer(message) {
  Offer(
    /// The projects, in the order drawn.
    cards: List(Card),
    now: Int,
    /// Opens a project's page.
    open_project: fn(String) -> message,
    /// Everything that waits on the owner, and the press that lists it.
    waiting: Waiting(message),
    /// What waits that no project's row says.
    also: List(Also(message)),
    /// The press that makes a project, on a page that may.
    create: Option(message),
  )
}

/// A count of things and the press that shows them.
pub type Waiting(message) {
  Waiting(count: Int, press: message)
}

/// Something that waits outside the projects' boards: a session's approval or
/// question, or finished work to read.
pub type Also(message) {
  Also(mark: mark.Mark, line: String, press: message)
}

/// The screen.
///
/// ## Examples
///
/// ```gleam
/// // projects_home.view(offer)
/// ```
pub fn view(offer: Offer(message)) -> Element(message) {
  html.section(
    [attribute.class("projects-home"), attribute.aria_label("Projects")],
    [
      head(offer),
      waiting(offer.waiting),
      html.ul(
        [attribute.class("project-rows project-also")],
        list.map(offer.also, also_row),
      ),
      keyed.ul(
        [attribute.class("project-rows")],
        list.map(offer.cards, fn(each) { #(each.id, row(offer, each)) }),
      ),
    ],
  )
}

/// The heading, with the press that makes a project.
fn head(offer: Offer(message)) -> Element(message) {
  html.header([attribute.class("projects-home-head")], [
    html.h2([], [html.text("Projects")]),
    case offer.create {
      Some(press) ->
        html.button(
          [
            attribute.type_("button"),
            attribute.class("home-new"),
            event.on_click(press),
          ],
          [html.text("New project")],
        )
      None -> element.none()
    },
  ])
}

/// The way to everything that waits, which a narrow screen needs because its
/// rail is a drawer. The stylesheet hides it where the rail stands beside the
/// page.
fn waiting(waiting: Waiting(message)) -> Element(message) {
  case waiting.count {
    0 -> element.none()
    count ->
      html.button(
        [
          attribute.type_("button"),
          attribute.class("projects-waiting"),
          event.on_click(waiting.press),
        ],
        [
          html.span([], [html.text("Waiting")]),
          html.span([attribute.class("projects-waiting-count")], [
            html.text(int.to_string(count) <> " ›"),
          ]),
        ],
      )
  }
}

/// One row for something that waits outside the boards.
fn also_row(also: Also(message)) -> Element(message) {
  html.li([attribute.class("project-row")], [
    html.button(
      [
        attribute.type_("button"),
        attribute.class("project-row-open"),
        event.on_click(also.press),
      ],
      [
        mark.view(also.mark),
        html.span([attribute.class("project-row-name")], [
          html.text("Sessions"),
        ]),
        html.span([attribute.class("project-row-line")], [
          html.text(also.line),
        ]),
      ],
    ),
  ])
}

/// One project: the whole row opens it.
fn row(offer: Offer(message), card: Card) -> Element(message) {
  html.li([attribute.class("project-row")], [
    html.button(
      [
        attribute.type_("button"),
        attribute.class("project-row-open"),
        event.on_click(offer.open_project(card.id)),
      ],
      [
        mark.view(mark_of(card.standing)),
        html.span([attribute.class("project-row-name")], [
          html.text(card.name),
        ]),
        html.span([attribute.class("project-row-line")], [
          html.text(line(card, offer.now)),
        ]),
      ],
    ),
    notes(card),
  ])
}

/// The mark for where a project stands.
///
/// ## Examples
///
/// ```gleam
/// assert projects_home.mark_of(project_cards.NeedsYou) == mark.Needs
/// ```
pub fn mark_of(standing: project_cards.Standing) -> mark.Mark {
  case standing {
    project_cards.NeedsYou -> mark.Needs
    project_cards.ForReview -> mark.Review
    project_cards.InWork -> mark.Working
    project_cards.Quiet | project_cards.Unread -> mark.Quiet
  }
}

/// The one line under a project's name: what waits and since when, or what is
/// running.
fn line(card: Card, now: Int) -> String {
  case card.standing, card.lead {
    project_cards.Unread, _ -> "This project's board could not be read."
    project_cards.Quiet, _ -> "Quiet"
    project_cards.NeedsYou, Some(ticket) ->
      case ticket.question {
        Some(asked) -> asked.text
        None -> "“" <> board.title_words(ticket) <> "” needs you"
      }
      <> aged(ticket, now)
    project_cards.NeedsYou, None -> "A reply or a setting waits for your word"
    project_cards.ForReview, Some(ticket) ->
      "“"
      <> board.title_words(ticket)
      <> "” is ready to review"
      <> aged(ticket, now)
    project_cards.InWork, Some(ticket) ->
      "Working on “" <> board.title_words(ticket) <> "”" <> aged(ticket, now)
    project_cards.ForReview, None -> "Work is ready to review"
    project_cards.InWork, None -> "Working"
  }
}

/// A ticket's age as a suffix, or nothing for a ticket with no time.
fn aged(ticket: board.Ticket, now: Int) -> String {
  case ticket.opened_ms {
    Some(_) -> " · " <> board.age_words(ticket.opened_ms, now)
    None -> ""
  }
}

/// What a source says about itself, such as why it is not being read.
fn notes(card: Card) -> Element(message) {
  case card.board {
    Some(held) ->
      element.fragment(
        list.map(held.notes, fn(each) {
          html.p([attribute.class("project-card-note")], [html.text(each)])
        }),
      )
    None -> element.none()
  }
}
