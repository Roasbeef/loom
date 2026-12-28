//// The home page's first screen for an owner who has projects
//// (protocol-change/106, the addendum on the project-first home).
////
//// Each project is a card: its name and folder, how much of it waits on the
//// owner or is being worked on, and the tickets that wait, each one press from
//// its thread. What waits outside any project, or across all of them, is one
//// press away at the top, so leading with projects hides nothing.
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

/// How many waiting tickets a card lists before it says how many more there are.
const listed = 3

/// What the screen draws and the messages its presses send.
pub type Offer(message) {
  Offer(
    /// The projects, in the order drawn.
    cards: List(Card),
    now: Int,
    /// Opens a project's page.
    open_project: fn(String) -> message,
    /// Opens a project's page on one of its tickets.
    open_ticket: fn(String, String) -> message,
    /// What waits across the whole home, and the press that lists it.
    needing: Waiting(message),
    /// What waits to be read, and the press that lists it.
    reviewing: Waiting(message),
    /// The press that makes a project, on a page that may.
    create: Option(message),
    /// The press that starts a session, on a page that may.
    starting: Option(message),
  )
}

/// A count of things across the home and the press that shows them.
pub type Waiting(message) {
  Waiting(count: Int, press: message)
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
      across(offer),
      keyed.ul(
        [attribute.class("project-cards")],
        list.map(offer.cards, fn(each) { #(each.id, card(offer, each)) }),
      ),
    ],
  )
}

/// The heading, with the presses that start a session or make a project.
fn head(offer: Offer(message)) -> Element(message) {
  html.header([attribute.class("projects-home-head")], [
    html.h2([], [html.text("Projects")]),
    action(offer.starting, "New session"),
    action(offer.create, "New project"),
  ])
}

/// A heading button, or nothing on a page that may not make the press.
fn action(press: Option(message), words: String) -> Element(message) {
  case press {
    Some(press) ->
      html.button(
        [
          attribute.type_("button"),
          attribute.class("home-new"),
          event.on_click(press),
        ],
        [html.text(words)],
      )
    None -> element.none()
  }
}

/// The two counts across every project and session. A count of nothing is not
/// drawn, and with neither the strip is empty.
fn across(offer: Offer(message)) -> Element(message) {
  html.div([attribute.class("projects-across")], [
    pill(offer.needing, "need you", "across-needs"),
    pill(offer.reviewing, "to review", "across-review"),
  ])
}

/// One count as a button, or nothing when the count is zero.
fn pill(
  waiting: Waiting(message),
  words: String,
  class: String,
) -> Element(message) {
  case waiting.count {
    0 -> element.none()
    count ->
      html.button(
        [
          attribute.type_("button"),
          attribute.class("across-pill " <> class),
          event.on_click(waiting.press),
        ],
        [html.text(int.to_string(count) <> " " <> words <> " ›")],
      )
  }
}

/// One project: the button that opens it, its waiting tickets and its notes.
fn card(offer: Offer(message), card: Card) -> Element(message) {
  html.li([attribute.class("project-card")], [
    html.button(
      [
        attribute.type_("button"),
        attribute.class("project-card-open"),
        event.on_click(offer.open_project(card.id)),
      ],
      [
        html.span([attribute.class("project-card-name")], [
          html.text(card.name),
        ]),
        html.span([attribute.class("project-card-folder")], [
          html.text(card.folder),
        ]),
        html.span([attribute.class("project-card-counts")], counts(card)),
      ],
    ),
    tickets(offer, card),
    notes(card),
  ])
}

/// What waits and what runs, or one quiet word. A board that could not be read
/// says so, so that it never looks like a project with nothing to do.
fn counts(card: Card) -> List(Element(message)) {
  case card.board {
    None -> [chip("board not read", "chip-quiet")]
    Some(_) ->
      case
        list.filter(
          [
            #(card.needing, "need you", "chip-needs"),
            #(card.reviewing, "to review", "chip-review"),
            #(card.working, "working", "chip-working"),
          ],
          fn(each) { each.0 > 0 },
        )
      {
        [] -> [chip("All clear", "chip-quiet")]
        shown ->
          list.map(shown, fn(each) {
            chip(int.to_string(each.0) <> " " <> each.1, each.2)
          })
      }
  }
}

fn chip(words: String, class: String) -> Element(message) {
  html.span([attribute.class("project-chip " <> class)], [html.text(words)])
}

/// The first waiting tickets, each a press from its thread, and how many more
/// there are.
fn tickets(offer: Offer(message), card: Card) -> Element(message) {
  // A project with nothing waiting draws no list at all.
  case card.waiting {
    [] -> element.none()
    waiting -> {
      let more = list.length(waiting) - listed

      html.div([attribute.class("project-card-tickets")], [
        keyed.ul(
          [],
          list.map(list.take(waiting, listed), fn(each) {
            #(each.id, ticket(offer, card.id, each))
          }),
        ),
        case more > 0 {
          True ->
            html.p([attribute.class("project-card-more")], [
              html.text("and " <> int.to_string(more) <> " more"),
            ])
          False -> element.none()
        },
      ])
    }
  }
}

/// One waiting ticket, a press from its thread.
fn ticket(
  offer: Offer(message),
  project: String,
  ticket: board.Ticket,
) -> Element(message) {
  html.li([], [
    html.button(
      [
        attribute.type_("button"),
        attribute.class("project-card-ticket"),
        event.on_click(offer.open_ticket(project, ticket.id)),
      ],
      [
        html.span([attribute.class("project-card-ticket-title")], [
          html.text(board.title_words(ticket)),
        ]),
        html.span([attribute.class("project-card-ticket-age")], [
          html.text(board.age_words(ticket.opened_ms, offer.now)),
        ]),
      ],
    ),
  ])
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
