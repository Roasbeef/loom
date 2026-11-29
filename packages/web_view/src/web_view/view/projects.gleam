//// The home's Projects section (protocol-change/106, the addendum on the web
//// view).
////
//// The section is a full-width table of the owner's projects, one row for each:
//// its workspace, how many of its tickets wait on a person, where its router
//// stands and the button that opens its page. Under a row is what is waiting in
//// that project: a project with nothing waiting is one line, and a project with
//// tickets that need a person lists them grouped by the daemon's stage word, most
//// urgent first, as buttons that open the project's page with that ticket
//// selected, and ends with the one line that counts the rest. The order, the
//// words and the ages come from `session_view/project_board`, which the
//// terminal's board screen uses too. A ticket's own view is
//// `view/ticket_thread`, which the project page and the inbox share.
////
//// ## What is drawn
////
//// Every ticket string is external text, made safe by
//// `session_view/project_board` when it decodes and drawn here as a text node
//// and nowhere else. No class, attribute, key or `href` is built from one. The
//// classes are fixed words, a row is keyed by the ticket's id (which the decoder
//// has checked is made of the characters the daemon's own ids use, so it holds
//// no tab, carriage return or newline), and the buttons send messages built from
//// the ids the server drew into the tree, never from anything the browser
//// supplies.
////
//// The section uses the home's existing tinted boxes with a hairline border.
//// There is no left accent bar and no shadow.
////
//// ## Flow
////
//// `section` → `projects_table` → `project` → `detail` → `ticket_row`
////
//// 1. `section` draws the heading and the table of the projects the page holds.
//// 2. `projects_table` draws the header row and a `project` for each project.
//// 3. `project` draws one project's summary row and its `detail` row.
//// 4. `detail` draws either the project's healthy line or its stage groups of
////    `ticket_row` buttons.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import lustre/attribute
import lustre/element.{type Element}
import lustre/element/html
import lustre/element/keyed
import lustre/event
import session_view/project_board as board
import web_view/projects.{type Loaded}

/// What the page offers for projects.
pub type Offer(message) {
  /// The page has no Projects section: it is not the owner's operating page, or
  /// the daemon holds no project. Nothing is drawn.
  Hidden

  /// The section is drawn.
  Shown(
    /// The projects as the last read gave them.
    projects: List(Loaded),
    /// The time of that read, in Unix milliseconds, which ages are counted from.
    now: Int,
    /// The message a ticket's button sends, given the project's id and the
    /// ticket's.
    open: fn(String, String) -> message,
    /// The message a project's "Open project" button sends, given the project's
    /// id.
    open_project: fn(String) -> message,
    /// The message the "New project" button sends, or none on a page that may
    /// not make a project.
    create: Option(message),
  )
}

/// What a memoized view keys on.
///
/// ## Examples
///
/// ```gleam
/// assert projects_view.keyed(projects_view.Hidden) == None
/// ```
pub fn keyed(offer: Offer(message)) -> Option(#(List(Loaded), Int)) {
  case offer {
    Hidden -> None
    Shown(projects:, now:, ..) -> Some(#(projects, now))
  }
}

/// The section, or nothing on a page that has none.
///
/// ## Examples
///
/// ```gleam
/// // projects_view.section(projects_view.Hidden)
/// ```
pub fn section(offer: Offer(message)) -> Element(message) {
  case offer {
    Hidden -> element.none()
    Shown(projects:, now:, open:, open_project:, create:) ->
      html.section(
        [
          attribute.class("home-group"),
          attribute.class("home-projects"),
          attribute.aria_label("Projects"),
        ],
        [
          html.div([attribute.class("home-group-head")], [
            html.h3([attribute.class("home-workspace")], [html.text("Projects")]),
            new_project(create),
          ]),
          ..case projects {
            [] -> [
              html.p([attribute.class("home-empty")], [
                html.text(
                  "No project yet. A project is one router for one repository. Choose a folder and Loom proposes how to check its work.",
                ),
              ]),
            ]
            [_, ..] -> [projects_table(projects, now, open, open_project)]
          }
        ],
      )
  }
}

/// The button that opens the page which makes a project.
fn new_project(create: Option(message)) -> Element(message) {
  case create {
    None -> element.none()
    Some(press) ->
      html.button(
        [
          attribute.type_("button"),
          attribute.class("home-new"),
          event.on_click(press),
        ],
        [html.text("New project")],
      )
  }
}

/// The projects as one full-width table: a row for each project with its
/// workspace, how many of its tickets need the owner, where its router stands and
/// the button that opens its page, and under that row what is waiting in it.
/// The stylesheet gives a table in the Projects folder the whole width of the
/// centre, because it is a list of projects and has no reading pane of its own.
fn projects_table(
  projects: List(Loaded),
  now: Int,
  open: fn(String, String) -> message,
  open_project: fn(String) -> message,
) -> Element(message) {
  html.table([attribute.class("projects-table")], [
    html.thead([], [
      html.tr([], [
        html.th([attribute.scope("col")], [html.text("Project")]),
        html.th([attribute.scope("col")], [html.text("Needs you")]),
        html.th([attribute.scope("col")], [html.text("Router")]),
        html.th([attribute.scope("col")], [html.text("")]),
      ]),
    ]),
    keyed.tbody(
      [],
      list.map(projects, fn(loaded) {
        #(loaded.id, project(loaded, now, open, open_project))
      }),
    ),
  ])
}

/// How many of a project's tickets wait on a person, as the table's cell says
/// it, or a sentence when the board could not be read.
fn needing_words(loaded: Loaded) -> String {
  case loaded.board {
    None -> "board not read"
    Some(held) ->
      case list.length(board.needing(held)) {
        0 -> "none"
        count -> int.to_string(count)
      }
  }
}

/// The router's phase in one word for the table, or that the daemon did not say.
fn router_cell(loaded: Loaded) -> String {
  case option.then(loaded.board, fn(held) { held.router }) {
    Some(state) -> state.phase
    None -> "not reported"
  }
}

/// One project: its summary row, and under it what is waiting in it.
fn project(
  loaded: Loaded,
  now: Int,
  open: fn(String, String) -> message,
  open_project: fn(String) -> message,
) -> Element(message) {
  element.fragment([
    html.tr([attribute.class("projects-row")], [
      html.th([attribute.scope("row")], [html.text(loaded.workspace)]),
      html.td([], [html.text(needing_words(loaded))]),
      html.td([], [html.text(router_cell(loaded))]),
      html.td([], [
        html.button(
          [
            attribute.type_("button"),
            attribute.class("inbox-btn"),
            event.on_click(open_project(loaded.id)),
          ],
          [html.text("Open project")],
        ),
      ]),
    ]),
    html.tr([attribute.class("projects-detail")], [
      html.td([attribute.colspan(4)], [detail(loaded, now, open)]),
    ]),
  ])
}

/// What is waiting in a project, under its row.
fn detail(
  loaded: Loaded,
  now: Int,
  open: fn(String, String) -> message,
) -> Element(message) {
  html.div([attribute.class("home-project")], [
    case loaded.board {
      None ->
        html.p([attribute.class("home-empty")], [
          html.text("This project's board could not be read."),
        ])
      Some(held) -> waiting(loaded.id, held, now, open)
    },
  ])
}

/// What is waiting in a project. A project with nothing that needs a person is
/// its one line; otherwise the stage groups and then the line.
fn waiting(
  id: String,
  held: board.Board,
  now: Int,
  open: fn(String, String) -> message,
) -> Element(message) {
  let health =
    html.p([attribute.class("home-empty")], [
      html.text(board.health_words(held)),
    ])

  // A project with nothing that needs a person is its one line; otherwise the
  // line follows the stage groups and counts the rest. What `observe` rules
  // would have done comes last, because it needs nobody yet.
  let waiting = case board.needing(held) {
    [] -> [health]
    needing ->
      list.append(list.map(board.groups(needing), group(id, _, now, open)), [
        health,
      ])
  }

  html.div(
    [],
    list.flatten([
      waiting,
      notes(held.notes),
      would(held.would),
      rules(held.rules),
    ]),
  )
}

/// What each source said about itself, one paragraph each, under the health
/// line. A source that cannot be read leaves nothing to count, so without this
/// the page would say only that nothing needs the owner. Every note is
/// external text drawn as a text node.
fn notes(rows: List(String)) -> List(Element(message)) {
  list.map(rows, fn(each) {
    html.p([attribute.class("home-empty home-source-note")], [html.text(each)])
  })
}

/// The configured rules, each with its mode, where its verdict stands and the
/// labelled count against what is needed, and under it the daemon's sentence
/// about what that verdict claims, and under that the rule's live run when the
/// daemon holds one. The page only shows this: a mode, a label and a verdict
/// run are changed from the terminal, because a live verdict spends model
/// calls and the terminal is where its confirmation is asked. Every string is
/// external text drawn as a text node.
fn rules(rows: List(board.Rule)) -> List(Element(message)) {
  case rows {
    [] -> []
    _ -> [
      html.div([attribute.class("home-project-stage")], [
        html.p([attribute.class("home-folder-path")], [html.text("RULES")]),
        html.ul(
          [attribute.class("home-list")],
          list.map(rows, fn(each) {
            html.li([attribute.class("home-folder home-detail")], [
              html.span([attribute.class("home-folder-name")], [
                html.text(board.rule_words(each)),
              ]),
              html.span([attribute.class("home-folder-path")], [
                html.text(each.words),
              ]),
              run_line(each.run),
            ])
          }),
        ),
      ]),
    ]
  }
}

/// A rule's live verdict run: its progress while it goes and its outcome in
/// the daemon's words after. A rule with no run draws nothing. The words are
/// external text and are drawn as a text node.
fn run_line(run: Option(board.Run)) -> Element(message) {
  case run {
    None -> element.none()
    Some(found) ->
      html.span([attribute.class("home-folder-path")], [
        html.text(board.run_words(found)),
      ])
  }
}

/// What `observe` rules recorded as work they would have done, newest first.
/// Every string is external text drawn as a text node, and the address of each
/// message is drawn as text too: no `href` is built from one.
fn would(rows: List(board.Would)) -> List(Element(message)) {
  case rows {
    [] -> []
    _ -> [
      html.div([attribute.class("home-project-stage")], [
        html.p([attribute.class("home-folder-path")], [
          html.text(
            "WOULD HAVE DONE (" <> int.to_string(list.length(rows)) <> ")",
          ),
        ]),
        html.ul(
          [attribute.class("home-list")],
          list.map(rows, fn(each) {
            html.li([attribute.class("home-folder home-detail")], [
              html.span([attribute.class("home-folder-name")], [
                html.text(board.would_words(each)),
              ]),
              case each.link {
                Some(link) ->
                  html.span([attribute.class("home-folder-path")], [
                    html.text(link),
                  ])
                None -> element.none()
              },
            ])
          }),
        ),
      ]),
    ]
  }
}

/// A stage heading and the tickets under it.
fn group(
  project: String,
  stage: board.Group,
  now: Int,
  open: fn(String, String) -> message,
) -> Element(message) {
  html.div([attribute.class("home-project-stage")], [
    html.p([attribute.class("home-folder-path")], [
      html.text(
        string.uppercase(stage.word)
        <> " ("
        <> int.to_string(list.length(stage.tickets))
        <> ")",
      ),
    ]),
    keyed.ul(
      [attribute.class("home-list")],
      list.map(stage.tickets, fn(each) {
        #(each.id, ticket_row(project, each, now, open))
      }),
    ),
  ])
}

/// One ticket as a button: its title, and its age.
fn ticket_row(
  project: String,
  each: board.Ticket,
  now: Int,
  open: fn(String, String) -> message,
) -> Element(message) {
  html.li([attribute.class("home-folder")], [
    html.button(
      [
        attribute.type_("button"),
        attribute.class("home-ticket"),
        event.on_click(open(project, each.id)),
      ],
      [
        html.span([attribute.class("home-folder-name")], [
          html.text(board.title_words(each)),
        ]),
        html.span([attribute.class("home-folder-path")], [
          html.text(board.age_words(each.opened_ms, now)),
        ]),
      ],
    ),
  ])
}
