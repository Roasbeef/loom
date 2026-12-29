//// A project's page (protocol-change/106, the addendum on the project page).
////
//// The page is the inbox's two panes while one project is open. On the left are
//// the project's router in one line, the request box that posts to the router
//// and the project's tickets by stage; on the right is what a link of the left
//// pane chose: the selected ticket, the router's activity or the project's
//// settings. The ticket is the inbox's own pane (`view/ticket_thread`, built by
//// the home, which holds the ticket's thread), so a ticket has the same controls
//// and check output wherever it is opened. This module decides nothing:
//// `web_view/project_page` holds the state and the rules, and every button
//// carries a message the server built from a board it holds.
////
//// ## What is drawn
////
//// Every word the daemon sent, a ticket's title, a decision's actor, a command in
//// a setting, is a text node. A decision is drawn from the fixed sentences of
//// `session_view/project_board.decision_words`, which carry the ticket's id and
//// never a trigger's text. The two forms accept exactly their fields: the
//// composer one (`request`), and the settings form five (`check`, `setup`,
//// `max_workers`, `protected_paths`, `workers_on`). The settings form is keyed by the revision
//// read, so a saved write refreshes the boxes and a refused one keeps the text.
////
//// ## Flow
////
//// `view` → `list_pane` → `right_pane` → `activity` / `settings_body`
////
//// 1. `view` lays out the two panes in the inbox's grid.
//// 2. `list_pane` draws the heading, the router's line, the request box and the
////    tickets by stage.
//// 3. `right_pane` draws the ticket, the activity or the settings, by what the
////    page chose.
//// 4. `activity` draws each decision of the router, with its ticket and reason.
//// 5. `settings_body` draws the settings form with each field's source, the
////    publishing buttons, the GitHub source and the rules.

import gleam/dynamic/decode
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
import session_view/project_held
import session_view/project_notebook
import session_view/project_settings_view as settings
import session_view/text_hygiene
import web_view/project_page.{type Form, type Page, type Publishing, type Source}
import web_view/projects.{type Loaded}
import web_view/view/inbox_parts as parts

/// What the page is given to draw.
pub type Offer(message) {
  Offer(
    /// The page's own state.
    page: Page,
    /// The project as the board read gave it, which holds the router's session.
    loaded: Loaded,
    /// The time of the last read, in Unix milliseconds, which ages count from.
    now: Int,
    /// The message a link of the left pane sends, given what the right pane is
    /// to show.
    choose: fn(project_page.Right) -> message,
    /// The worker's label for a ticket, when the home lists its session and the
    /// label is worth showing.
    worker: fn(board.Ticket) -> Option(String),
    /// The shared ticket pane for the selected ticket, drawn by the home because
    /// the home holds the ticket's thread. None when the page holds no thread for
    /// the selection, which the pane says in words.
    ticket: Option(Element(message)),
    /// The message that opens the router's session, or none when the page may
    /// not.
    open_router: Option(message),
    /// The message the composer sends, given the request's text.
    request: fn(String) -> message,
    /// The message the settings form sends, given what its boxes held.
    save: fn(Form) -> message,
    /// The message a publishing button sends, given what it asks for.
    publish: fn(Publishing) -> message,
    /// The message a GitHub source control sends, given what it asks for.
    source: fn(Source) -> message,
    /// The message a rule's control sends, given what it asks of the daemon.
    govern: fn(projects.Governance) -> message,
    /// The message that asks for a live verdict's confirmation, given the rule.
    verdict_ask: fn(String) -> message,
    /// The message that declines the confirmation.
    verdict_keep: message,
    /// The message that closes the page.
    back: message,
    /// The message that shows the left pane again on a narrow screen.
    list_shown: message,
  )
}

/// What the GitHub section draws and the messages it sends. It is self-contained,
/// so a page that lays its settings out differently can call it with these four
/// values and nothing else of the project page.
pub type SourcesOffer(message) {
  SourcesOffer(
    /// What the page knows of the settings, which hold the switch, the allow
    /// list and the presets.
    settings: project_page.Reading,
    /// Whether a request is with the daemon, so the controls ask nothing more.
    composing: project_page.Composing,
    /// The message a source control sends, given what it asks for.
    source: fn(Source) -> message,
    /// The names of the rules the board lists, so a preset that is on and has no
    /// rule yet can say it is starting.
    known_rules: List(String),
  )
}

/// What the rules section draws and the messages it sends. It needs the board
/// the page holds, the labelling state and the four messages, and no other part
/// of the project page.
pub type RulesOffer(message) {
  RulesOffer(
    /// The project's board, which holds the rules and what `observe` would have
    /// done, or none when it did not decode.
    board: Option(board.Board),
    /// Whether a request is with the daemon.
    composing: project_page.Composing,
    /// The triggers of one rule that want a label, when the person asked.
    labels: Option(board.Labels),
    /// The rule whose live verdict awaits confirmation.
    confirming: Option(String),
    /// The message a rule's control sends, given what it asks of the daemon.
    govern: fn(projects.Governance) -> message,
    /// The message that asks for a live verdict's confirmation.
    verdict_ask: fn(String) -> message,
    /// The message that declines the confirmation.
    verdict_keep: message,
    /// What the daemon last refused of one rule, with the rule's name.
    note: Option(#(String, project_page.Note)),
  )
}

/// The sources section's offer, from the page's.
fn sources_offer(offer: Offer(message)) -> SourcesOffer(message) {
  SourcesOffer(
    settings: offer.page.settings,
    composing: offer.page.composing,
    source: offer.source,
    known_rules: case offer.loaded.board {
      Some(held) -> list.map(held.rules, fn(each) { each.name })
      None -> []
    },
  )
}

/// The rules section's offer, from the page's.
fn rules_offer(offer: Offer(message)) -> RulesOffer(message) {
  RulesOffer(
    board: offer.loaded.board,
    composing: offer.page.composing,
    labels: offer.page.labels,
    confirming: offer.page.confirming,
    govern: offer.govern,
    verdict_ask: offer.verdict_ask,
    verdict_keep: offer.verdict_keep,
    note: offer.page.rule_note,
  )
}

/// The page: the inbox's two panes. The list on the left is the project's
/// router line, the request box and its tickets by stage; the pane on the right
/// is what the left pane's links chose.
///
/// ## Examples
///
/// ```gleam
/// // project_page_view.view(offer)
/// ```
pub fn view(offer: Offer(message)) -> Element(message) {
  html.div(
    [
      attribute.class("inbox"),
      attribute.class("project-two-pane"),
      attribute.aria_label("Project"),
    ],
    [list_pane(offer), right_pane(offer)],
  )
}

/// How the right pane is shown on a narrow screen: over the list once a link
/// chose it, and behind the list until then.
pub fn opening(page: Page) -> parts.Opening {
  case page.reveal {
    project_page.PaneShown -> parts.ByPress
    project_page.ListShown -> parts.ByDefault
  }
}

/// The left pane: the heading and its way back, the router's line, the request
/// box, the tickets that change the same files and the tickets.
fn list_pane(offer: Offer(message)) -> Element(message) {
  html.div(
    [attribute.class("inbox-list"), attribute.class("project-list")],
    list.flatten([
      [
        html.div([attribute.class("project-head")], [
          html.button(
            [
              attribute.type_("button"),
              attribute.class("inbox-btn"),
              event.on_click(offer.back),
            ],
            [html.text("‹ Projects")],
          ),
          html.h2([attribute.class("project-name")], [
            html.text(folder_name(offer.loaded.workspace)),
          ]),
        ]),
        // The whole path is a quiet line of its own, as text: a path is never
        // an attribute.
        html.p([attribute.class("project-path")], [
          html.text(offer.loaded.workspace),
        ]),
        router_line(offer),
      ],
      composer(offer),
      replies(offer),
      proposals(offer),
      overlaps(offer),
      tickets(offer),
    ]),
  )
}

/// A project's name as the crumb and the inbox's eyebrow say it: the last folder
/// of its workspace path. A path with no folder in it is drawn as it is.
///
/// ## Examples
///
/// ```gleam
/// // project_page_view.folder_name("/src/loom/") == "loom"
/// ```
pub fn folder_name(path: String) -> String {
  case
    list.last(list.filter(string.split(path, "/"), fn(each) { each != "" }))
  {
    Ok(name) -> name
    Error(Nil) -> path
  }
}

/// The router's state in one line, with the links that choose the right pane's
/// Activity and Settings and the way to the router's session. A daemon that
/// predates the read says nothing of the router's state, and the line says so.
fn router_line(offer: Offer(message)) -> Element(message) {
  // The board carries the router's state only from a daemon that reports it.
  let words = case option.then(offer.loaded.board, fn(held) { held.router }) {
    Some(state) -> router_words(state)
    None -> "The daemon did not report the router's state."
  }

  // Each link chooses what the right pane shows.
  let link = fn(label, right) {
    html.button(
      [
        attribute.type_("button"),
        attribute.class("inbox-btn"),
        event.on_click(offer.choose(right)),
      ],
      [html.text(label)],
    )
  }

  // The router's question stands above the box that answers it. It is text a
  // model wrote after reading what strangers did, so it is only ever text.
  let asking =
    option.then(offer.loaded.board, fn(held) { held.router })
    |> option.then(fn(state) { state.asking })
    |> option.map(fn(text) {
      html.p([attribute.class("project-line")], [
        html.text("The router asks you: " <> text),
      ])
    })
    |> option.lazy_unwrap(element.none)

  html.div([attribute.class("project-block")], [
    html.p([attribute.class("project-line")], [html.text(words)]),
    asking,
    html.div([attribute.class("inbox-acts")], [
      link("Activity", project_page.Activity),
      link("Settings", project_page.Settings),
      case offer.open_router {
        Some(press) ->
          html.button(
            [
              attribute.type_("button"),
              attribute.class("inbox-btn"),
              event.on_click(press),
            ],
            [html.text("Router's session")],
          )
        None -> element.none()
      },
    ]),
  ])
}

/// The router's state in a sentence.
fn router_words(state: board.Router) -> String {
  // The queue's length is worded as none, one or a count.
  let queued = case state.queued {
    0 -> "nothing waits for it"
    1 -> "1 request waits for it"
    count -> int.to_string(count) <> " requests wait for it"
  }

  // The phase decides how the router's state is worded.
  case state.phase {
    "busy" ->
      "The router is deciding on "
      <> int.to_string(state.offered)
      <> ", and "
      <> queued
      <> "."
    "idle" -> "The router is idle, and " <> queued <> "."
    other -> "The router reports " <> other <> ", and " <> queued <> "."
  }
}

/// The right pane: the ticket the left pane's row chose, the router's activity
/// or the project's settings.
fn right_pane(offer: Offer(message)) -> Element(message) {
  case offer.page.right {
    project_page.Ticket(_) ->
      case offer.ticket {
        Some(pane) -> pane
        None ->
          reading(offer, "Ticket", [
            html.p([attribute.class("inbox-meta")], [
              html.text("This ticket is not on the board."),
            ]),
          ])
      }
    project_page.Activity -> reading(offer, "Activity", activity(offer))
    project_page.Settings -> reading(offer, "Settings", settings_body(offer))
  }
}

/// A reading pane of the project page that is not a ticket: an eyebrow naming
/// the project, the title and the body, with the back control that shows the
/// list on a narrow screen.
fn reading(
  offer: Offer(message),
  title: String,
  body: List(Element(message)),
) -> Element(message) {
  parts.pane_named(
    "‹ Project",
    opening(offer.page),
    offer.list_shown,
    [
      parts.eyebrow("Project", folder_name(offer.loaded.workspace), None),
      parts.title(title),
      ..body
    ],
    [],
    element.none(),
  )
}

/// What the router decided about the triggers it was given, newest first, as the
/// daemon records it: which trigger became which ticket, or was declined, with
/// its reason. A trigger is never drawn by its text.
fn activity(offer: Offer(message)) -> List(Element(message)) {
  case option.map(offer.loaded.board, fn(held) { held.decisions }) {
    None | Some([]) -> [
      html.p([attribute.class("inbox-meta")], [
        html.text("The router has decided nothing yet."),
      ]),
    ]
    Some(rows) -> [
      keyed.ul(
        [attribute.class("inbox-thread")],
        list.map(rows, fn(each) { #(each.trigger, decision(offer, each)) }),
      ),
    ]
  }
}

/// One decision: the sentence, which says who decided, the ticket it opened or
/// joined by its title (a button that selects it, when the board still holds it),
/// the reason the decider gave, and how long ago the trigger arrived. The reason
/// and the title are text nodes.
fn decision(offer: Offer(message), each: board.Decision) -> Element(message) {
  html.li([], [
    html.p([], [html.text(board.decision_words(each))]),
    named_ticket(offer, each),
    case each.reason {
      Some(why) ->
        html.p([attribute.class("inbox-meta")], [html.text("Reason: " <> why)])
      None -> element.none()
    },
    html.p([attribute.class("inbox-meta")], [
      html.text(case board.age_words(each.at_ms, offer.now) {
        "now" -> "just now"
        "?" -> "at an unknown time"
        age -> age <> " ago"
      }),
    ]),
  ])
}

/// The ticket a decision named, by its title. A ticket the board no longer holds
/// is said so, and a decision that named none draws nothing.
fn named_ticket(
  offer: Offer(message),
  each: board.Decision,
) -> Element(message) {
  case each.ticket {
    None -> element.none()
    Some(id) ->
      case
        option.map(offer.loaded.board, fn(held) {
          list.find(held.tickets, fn(found) { found.id == id })
        })
      {
        Some(Ok(found)) ->
          html.p([attribute.class("inbox-meta")], [
            html.text("Ticket: "),
            html.button(
              [
                attribute.type_("button"),
                attribute.class("inbox-btn"),
                event.on_click(offer.choose(project_page.Ticket(id))),
              ],
              [html.text(board.title_words(found))],
            ),
          ])
        Some(Error(Nil)) | None ->
          html.p([attribute.class("inbox-meta")], [
            html.text("Ticket: no longer on the board."),
          ])
      }
  }
}

/// The request box and its button. The box is keyed by how many requests the page
/// has sent, so a recorded request leaves an empty box.
fn composer(offer: Offer(message)) -> List(Element(message)) {
  let out = offer.page.composing == project_page.Sending

  [
    html.div([attribute.class("project-block")], [
      keyed.div([attribute.class("relayed-reply")], [
        #(
          "request-" <> int.to_string(offer.page.sent),
          html.form(
            [
              attribute.class("place-composer"),
              event.on("submit", one_field("request", offer.request))
                |> event.prevent_default,
            ],
            [
              html.textarea(
                [
                  attribute.name("request"),
                  attribute.class("composer-name"),
                  attribute.aria_label("Request"),
                  attribute.placeholder("Ask the project for work"),
                  attribute.attribute("rows", "3"),
                  attribute.attribute(
                    "maxlength",
                    int.to_string(project_page.request_limit),
                  ),
                ],
                "",
              ),
              html.div([attribute.class("cbar")], [
                html.button(
                  [
                    attribute.type_("submit"),
                    attribute.class("place-send"),
                    attribute.disabled(out),
                  ],
                  [
                    html.text(case out {
                      True -> "Sending"
                      False -> "Send to the router"
                    }),
                  ],
                ),
              ]),
            ],
          ),
        ),
      ]),
      case offer.page.request_note {
        Some(note) -> noted(note)
        None -> element.none()
      },
    ]),
  ]
}

/// What the page said about an act, in words. A refusal stays until the next act.
fn noted(note: project_page.Note) -> Element(message) {
  case note {
    project_page.Told(words) ->
      html.p([attribute.class("home-note")], [html.text(words)])
    project_page.Refusal(words) ->
      html.p([attribute.class("home-note"), attribute.class("refused")], [
        html.text(words),
      ])
  }
}

/// The router's replies to people outside the project, each whole, with the two
/// buttons that rule on it. They come first because somebody is waiting for
/// each, and sending one posts it as the owner, which the section says.
fn replies(offer: Offer(message)) -> List(Element(message)) {
  let waiting =
    option.map(offer.loaded.board, fn(held) { held.held })
    |> option.unwrap([])

  // A project with nothing waiting has no heading either.
  case waiting {
    [] -> []
    [_, ..] -> [
      parts.group(
        parts.band(
          "REPLIES TO SEND",
          Some(list.length(waiting)),
          "The router wrote these. None is posted until you send it.",
          parts.Plain,
        ),
        list.map(waiting, reply_row(offer, _)),
      ),
    ]
  }
}

/// One waiting reply. Its text was shaped by a stranger's message, so it is a
/// text node, with its Markdown showing and never cut: the owner is about to sign it.
fn reply_row(
  offer: Offer(message),
  waiting: project_held.Held,
) -> Element(message) {
  let button = fn(words, ruling) {
    html.button(
      [
        attribute.type_("button"),
        attribute.class("inbox-btn"),
        attribute.disabled(offer.page.composing == project_page.Sending),
        event.on_click(offer.govern(projects.SettleReply(waiting.key, ruling))),
      ],
      [html.text(words)],
    )
  }

  html.div([attribute.class("project-block")], [
    html.div([attribute.class("inbox-quote")], [
      html.b([attribute.class("inbox-quote-source")], [
        html.text(project_held.heading(waiting)),
      ]),
      html.pre([attribute.class("peek-text")], [
        html.text(text_hygiene.multiline(waiting.text)),
      ]),
      html.p([], [html.text(project_held.sending(waiting))]),
    ]),
    html.div([attribute.class("inbox-acts")], [
      button("Send", project_held.Send),
      button("Discard", project_held.Discard),
    ]),
  ])
}

/// The settings the router proposed, each with the value it has and the one it
/// would get. Approving one puts it in force, so both are shown whole.
fn proposals(offer: Offer(message)) -> List(Element(message)) {
  let waiting =
    option.map(offer.loaded.board, fn(held) { held.proposals })
    |> option.unwrap([])

  // A project with nothing waiting has no heading either.
  case waiting {
    [] -> []
    [_, ..] -> [
      parts.group(
        parts.band(
          "PROPOSED SETTINGS",
          Some(list.length(waiting)),
          "The router proposed these. Nothing changes until you approve.",
          parts.Plain,
        ),
        list.map(waiting, proposal_row(offer, _)),
      ),
    ]
  }
}

/// One proposed setting. Every text of it is the router's, so all of it is text
/// nodes.
fn proposal_row(
  offer: Offer(message),
  waiting: project_notebook.Proposal,
) -> Element(message) {
  let button = fn(ruling, words) {
    governing_button(offer, projects.SettleProposal(waiting.id, ruling), words)
  }

  // A setting with no value has nothing to compare with.
  let before = case waiting.now {
    "" -> element.none()
    now -> quoted("Now", now)
  }

  html.div([attribute.class("project-block")], [
    html.p([attribute.class("project-line")], [
      html.text(project_notebook.change_words(waiting)),
    ]),
    before,
    quoted("Proposed", waiting.value),
    html.p([attribute.class("home-note")], [html.text(waiting.reason)]),
    html.div([attribute.class("inbox-acts")], [
      button(project_notebook.Approve, "Approve"),
      button(project_notebook.Decline, "Decline"),
    ]),
  ])
}

/// What the router keeps in mind, under the settings, with the owner's words each
/// rests on and a button that drops it.
fn remembered(offer: Offer(message)) -> List(Element(message)) {
  let notes =
    option.map(offer.loaded.board, fn(held) { held.remembered })
    |> option.unwrap([])

  // A router with no notes needs no section to say so.
  case notes {
    [] -> []
    [_, ..] -> [
      parts.group(
        parts.band(
          "WHAT THE ROUTER REMEMBERS",
          Some(list.length(notes)),
          "It keeps only what you told it, and reads these before it decides.",
          parts.Plain,
        ),
        list.map(notes, fn(note) {
          html.div([attribute.class("project-block")], [
            html.p([attribute.class("project-line")], [html.text(note.text)]),
            quoted("You wrote", note.said),
            html.div([attribute.class("inbox-acts")], [
              governing_button(offer, projects.DropNote(note.id), "Forget"),
            ]),
          ])
        }),
      ),
    ]
  }
}

/// A button that sends one governance request, and is off while another is out.
fn governing_button(
  offer: Offer(message),
  request: projects.Governance,
  words: String,
) -> Element(message) {
  html.button(
    [
      attribute.type_("button"),
      attribute.class("inbox-btn"),
      attribute.disabled(offer.page.composing == project_page.Sending),
      event.on_click(offer.govern(request)),
    ],
    [html.text(words)],
  )
}

/// A text with what it is above it, whole and with its lines.
fn quoted(label: String, text: String) -> Element(message) {
  html.div([attribute.class("inbox-quote")], [
    html.b([attribute.class("inbox-quote-source")], [html.text(label)]),
    html.pre([attribute.class("peek-text")], [html.text(text)]),
  ])
}

/// The open tickets that change the same files, above the tickets, because two
/// that conflict are best settled before either is merged. A board with nothing
/// to report draws nothing.
fn overlaps(offer: Offer(message)) -> List(Element(message)) {
  let found =
    option.map(offer.loaded.board, fn(held) { held.overlaps })
    |> option.unwrap(board.Overlaps([], 0, 0))
  let rows =
    list.append(
      list.map(found.pairs, overlap_row(offer, _)),
      list.map(board.overlap_gaps(found), fn(each) {
        html.p([attribute.class("inbox-empty")], [html.text(each)])
      }),
    )

  // The heading counts the pairs found, which may exceed the ones listed.
  case rows {
    [] -> []
    [_, ..] -> [
      parts.group(
        parts.band("SAME FILES", Some(found.total), "", parts.Plain),
        rows,
      ),
    ]
  }
}

/// One pair: a button for each ticket, and what the two do to each other. File
/// names are a worker's words, so they are text and never an address. A ticket
/// past the board's first page can't be opened from here, so it is only named.
fn overlap_row(offer: Offer(message), pair: board.Overlap) -> Element(message) {
  let listed =
    option.map(offer.loaded.board, fn(held) { held.tickets })
    |> option.unwrap([])
  let link = fn(party: board.Party) {
    let words = html.text(board.party_words(party))

    // The page honours a press only for a ticket the board holds.
    case list.any(listed, fn(each) { each.id == party.id }) {
      True ->
        html.button(
          [
            attribute.type_("button"),
            attribute.class("inbox-btn"),
            event.on_click(offer.choose(project_page.Ticket(party.id))),
          ],
          [words],
        )
      False -> html.span([], [words])
    }
  }

  html.div([attribute.class("project-block")], [
    html.div([attribute.class("inbox-acts")], [
      link(pair.left),
      link(pair.right),
    ]),
    html.p([attribute.class("inbox-meta")], [
      html.text(board.overlap_words(pair)),
    ]),
  ])
}

/// The tickets by stage, most urgent first, each as a row that chooses the
/// ticket for the right pane. When the board holds more tickets than its first
/// page, a line says how many it shows, because the rest are the quieter ones.
fn tickets(offer: Offer(message)) -> List(Element(message)) {
  case offer.loaded.board {
    None -> [
      html.p([attribute.class("inbox-empty")], [
        html.text("This project's board could not be read."),
      ]),
    ]
    Some(held) ->
      case held.tickets {
        [] -> [
          html.p([attribute.class("inbox-empty")], [
            html.text("No ticket yet."),
          ]),
        ]
        rows ->
          list.append(
            list.map(board.groups(board.ordered(rows)), fn(stage) {
              group(offer, stage)
            }),
            shown_of(held),
          )
      }
  }
}

/// "Showing N of M" when the board holds more than it shows.
fn shown_of(held: board.Board) -> List(Element(message)) {
  let shown = list.length(held.tickets)

  // A board that holds more than it shows says how many it shows.
  case held.total > shown {
    True -> [
      html.p([attribute.class("inbox-empty")], [
        html.text(
          "Showing "
          <> int.to_string(shown)
          <> " of "
          <> int.to_string(held.total)
          <> " tickets. The ones that need you come first.",
        ),
      ]),
    ]
    False -> []
  }
}

/// A stage heading and its tickets.
fn group(offer: Offer(message), stage: board.Group) -> Element(message) {
  parts.group(
    parts.band(
      string.uppercase(stage.word),
      Some(list.length(stage.tickets)),
      "",
      parts.Plain,
    ),
    list.map(stage.tickets, fn(each) { ticket_row(offer, each) }),
  )
}

/// One ticket as a row: its title, its stage as a chip, its worker, and its age.
/// The row never shows the ticket's raw id.
fn ticket_row(offer: Offer(message), each: board.Ticket) -> Element(message) {
  let chosen = project_page.Ticket(each.id)

  parts.row(
    parts.Facts(
      reading: parts.Read,
      name: board.title_words(each),
      age: option.map(each.opened_ms, fn(_) {
        parts.Age(board.age_words(each.opened_ms, offer.now), parts.Ordinary)
      }),
      kind: board.stage_word(each.stage),
      head: parts.words(worker(offer, each)),
      selection: case offer.page.right == chosen {
        True -> parts.Selected
        False -> parts.Unselected
      },
    ),
    offer.choose(chosen),
  )
}

/// What follows a row's stage chip: the worker's label when the home has one that
/// is not the ticket's own title or a placeholder, and nothing otherwise, so a
/// row never repeats its stage or names a worker "worker".
fn worker(offer: Offer(message), each: board.Ticket) -> String {
  option.unwrap(offer.worker(each), "")
}

/// The body of the Settings pane: the notice the last act left, the settings,
/// the GitHub source and the rules.
fn settings_body(offer: Offer(message)) -> List(Element(message)) {
  list.flatten([
    case offer.page.notice {
      Some(note) -> [noted(note)]
      None -> []
    },
    settings(offer),
    remembered(offer),
    sources_section(sources_offer(offer)),
    rules_section(rules_offer(offer)),
  ])
}

/// The settings in force, the form that changes them and the publishing buttons.
fn settings(offer: Offer(message)) -> List(Element(message)) {
  case offer.page.settings {
    project_page.Unread -> [
      html.p([attribute.class("home-folder-path")], [html.text("SETTINGS")]),
      html.p([attribute.class("home-empty")], [
        html.text("The settings have not been read."),
      ]),
    ]
    project_page.Held(held) -> [
      settings_form(offer, held),
      ..publishing(offer, held)
    ]
  }
}

/// The rules the project reads its triggers with, from the board the page holds:
/// each one's mode and where its verdict stands, the controls that change them,
/// what `observe` would have done, and the triggers that want a label.
///
/// Every sentence of the daemon, every actor and every message of a stranger is
/// a text node, and the address a message came from is text and never a link.
pub fn rules_section(offer: RulesOffer(message)) -> List(Element(message)) {
  case offer.board {
    None -> []
    Some(held) ->
      case held.rules, held.would {
        [], [] -> []
        listed, would ->
          list.flatten([
            [
              html.p([attribute.class("home-folder-path")], [html.text("RULES")]),
            ],
            [
              html.ul(
                [attribute.class("home-list")],
                list.map(listed, fn(each) { rule_row(offer, each) }),
              ),
            ],
            labels(offer),
            would_have_done(offer, would),
          ])
      }
  }
}

/// One rule: its words, the modes it can be set to, the way to its triggers and
/// the two-press live verdict. The daemon decides `auto`, and its refusal is
/// shown in its own words.
fn rule_row(offer: RulesOffer(message), each: board.Rule) -> Element(message) {
  let out = offer.composing == project_page.Sending
  let press = fn(words, message) {
    html.button(
      [
        attribute.type_("button"),
        attribute.class("home-new"),
        attribute.disabled(out),
        event.on_click(message),
      ],
      [html.text(words)],
    )
  }
  let mode = fn(word) {
    case each.mode == word {
      True -> element.none()
      False ->
        press(
          "Set to " <> word,
          offer.govern(projects.SetMode(each.name, word)),
        )
    }
  }

  // A rule with nothing labelled has no verdict to run, so the row says to label
  // first. With some, the first press asks with the cost in the question, and the
  // second runs.
  let verdict = case each.labelled == 0, offer.confirming == Some(each.name) {
    True, True | True, False ->
      html.span([attribute.class("home-card-fact")], [
        html.text("Label triggers first"),
      ])
    False, True ->
      html.span([attribute.class("home-card-fact")], [
        html.text(project_page.verdict_question(each.name, each.labelled)),
        press("Run it", offer.govern(projects.Verdict(each.name))),
        press("Cancel", offer.verdict_keep),
      ])
    False, False -> press("Run a live verdict", offer.verdict_ask(each.name))
  }

  html.li([attribute.class("home-folder home-detail")], [
    html.span([attribute.class("home-folder-name")], [
      html.text(board.rule_words(each)),
    ]),
    mode("off"),
    mode("observe"),
    mode("auto"),
    press("Label its triggers", offer.govern(projects.ReadLabels(each.name))),
    nothing_to_label(offer, each),
    verdict,
    refused_beside(offer, each),
  ])
}

/// Why "Label its triggers" shows nothing, beside its control: the read of this
/// rule's triggers found none, which is because none has arrived from the source.
fn nothing_to_label(
  offer: RulesOffer(message),
  each: board.Rule,
) -> Element(message) {
  // Only a read of this rule that found no candidate says it.
  case offer.labels {
    Some(read) if read.rule == each.name && read.candidates == [] ->
      html.span([attribute.class("home-card-fact")], [
        html.text(
          "No triggers have arrived from the source yet, so there is nothing to label.",
        ),
      ])
    Some(_) | None -> element.none()
  }
}

/// The daemon's refusal of this rule's last act, in its own words, beside the rule
/// and kept until the person acts on the rule again.
fn refused_beside(
  offer: RulesOffer(message),
  each: board.Rule,
) -> Element(message) {
  // A refusal of another rule is drawn beside that rule.
  case offer.note {
    Some(#(named, note)) if named == each.name -> noted(note)
    Some(_) | None -> element.none()
  }
}

/// The triggers of one rule that want a label, when the person asked for them.
fn labels(offer: RulesOffer(message)) -> List(Element(message)) {
  case offer.labels {
    None -> []
    Some(read) -> [
      html.p([attribute.class("home-folder-path")], [
        html.text(
          "LABEL "
          <> read.rule
          <> ": "
          <> int.to_string(read.labelled)
          <> " of "
          <> int.to_string(read.needed)
          <> " labelled",
        ),
      ]),
      html.ul(
        [attribute.class("home-list")],
        list.map(read.candidates, fn(each) {
          judged_row(
            offer,
            each.trigger,
            each.actor <> ": " <> each.text <> " (" <> each.recorded <> ")",
          )
        }),
      ),
    ]
  }
}

/// What `observe` would have done: each message as words, its address as text,
/// and the two judgements that act on it. A label is how a person says whether
/// the project should have taken the message on, and it feeds a live verdict.
fn would_have_done(
  offer: RulesOffer(message),
  would: List(board.Would),
) -> List(Element(message)) {
  case would {
    [] -> []
    _ -> [
      html.p([attribute.class("home-folder-path")], [
        html.text("WOULD HAVE DONE (observe)"),
      ]),
      html.ul(
        [attribute.class("home-list")],
        list.map(would, fn(each) {
          judged_row(
            offer,
            each.trigger,
            board.would_words(each)
              <> case each.link {
              Some(address) -> " " <> address
              None -> ""
            },
          )
        }),
      ),
    ]
  }
}

/// One message with the two judgements that label it. Its words are a text node.
fn judged_row(
  offer: RulesOffer(message),
  trigger: String,
  words: String,
) -> Element(message) {
  let out = offer.composing == project_page.Sending
  let judge = fn(label, word) {
    html.button(
      [
        attribute.type_("button"),
        attribute.class("home-new"),
        attribute.disabled(out),
        event.on_click(offer.govern(projects.Label(trigger, word))),
      ],
      [html.text(label)],
    )
  }

  html.li([attribute.class("home-folder home-detail")], [
    html.span([attribute.class("home-folder-name")], [html.text(words)]),
    judge("Should have taken it", "accept"),
    judge("Should not have", "reject"),
  ])
}

/// The GitHub source: whether the project reads its repository, whose comments
/// may start work, and the rule presets. The source is off until a person turns
/// it on, and a preset's rule starts in `observe`. Every login is a text node
/// and every button carries a message built here from the settings read.
pub fn sources_section(offer: SourcesOffer(message)) -> List(Element(message)) {
  // Nothing is drawn before the settings were read, since they hold the switch.
  case offer.settings {
    project_page.Unread -> []
    project_page.Held(held) -> {
      let out = offer.composing == project_page.Sending
      let on = project_page.value_of(held, "github") == ["on"]
      let turned = project_page.value_of(held, "presets")
      let allowed = project_page.value_of(held, "github_allow")
      let button = fn(words, change) {
        html.button(
          [
            attribute.type_("button"),
            attribute.class("home-new"),
            attribute.disabled(out),
            event.on_click(offer.source(change)),
          ],
          [html.text(words)],
        )
      }

      list.flatten([
        [
          html.p([attribute.class("home-folder-path")], [html.text("GITHUB")]),
          case on {
            True ->
              html.p([attribute.class("home-card-fact")], [
                html.text("This project reads its repository. "),
                button("Turn the source off", project_page.SourceOff),
              ])
            False ->
              html.p([attribute.class("home-card-fact")], [
                html.text(
                  "Off. Nothing is read from GitHub until you turn it on. ",
                ),
                button("Turn the source on", project_page.SourceOn),
              ])
          },
        ],
        case on {
          False -> []
          True -> [
            allow_form(offer, held.revision, allowed),
            replies_switch(held, button),
            ..presets(offer, held, turned, out)
          ]
        },
      ])
    }
  }
}

/// Whether a reply to somebody on the allow list waits. The words for turning it
/// on say who can read the reply, because the list says who may ask and not who
/// is watching.
fn replies_switch(
  held: settings.Settings,
  button: fn(String, Source) -> Element(message),
) -> Element(message) {
  // The page shows the state in force and only the button that changes it.
  let #(words, action) = case project_page.value_of(held, "github_replies") {
    ["allowed"] -> #(
      "Replies to people on the list are posted without waiting for you. ",
      button(
        "Hold every reply",
        project_page.RepliesUnread(project_page.Unswitched),
      ),
    )
    _ -> #(
      "Every reply waits for you to send it. If replies to people on the list go out by themselves, anyone who can see the thread can read them before you do. ",
      button(
        "Send replies to the list",
        project_page.RepliesUnread(project_page.Switched),
      ),
    )
  }

  html.p([attribute.class("home-card-fact")], [html.text(words), action])
}

/// The allow list's form: one box, started as the list in force. An empty list
/// means the login `gh` is signed in as, and says so.
fn allow_form(
  offer: SourcesOffer(message),
  revision: Int,
  allowed: List(String),
) -> Element(message) {
  keyed.div([], [
    #(
      "allow-" <> int.to_string(revision),
      html.form(
        [
          attribute.class("place-composer"),
          event.on(
            "submit",
            one_field("allow", fn(text) {
              offer.source(project_page.AllowSet(text))
            }),
          )
            |> event.prevent_default,
        ],
        [
          box("allow", "Allowed logins", string.join(allowed, " ")),
          html.p([attribute.class("inbox-hint")], [
            html.text(
              "Logins whose issues and comments may start work, separated by spaces. Name at least one: Loom posts as your own login, so your own comments are skipped and a blank list admits no one.",
            ),
          ]),
          html.div([attribute.class("inbox-acts")], [
            html.button(
              [
                attribute.type_("submit"),
                attribute.class("inbox-btn"),
                attribute.disabled(offer.composing == project_page.Sending),
              ],
              [html.text("Save the allow list")],
            ),
          ]),
        ],
      ),
    ),
  ])
}

/// One row for each preset the daemon offers, with its switch. A new rule starts
/// in observe: it is offered to the router and records what would have been done.
fn presets(
  offer: SourcesOffer(message),
  held: settings.Settings,
  turned: List(String),
  out: Bool,
) -> List(Element(message)) {
  [
    html.p([attribute.class("home-folder-path")], [
      html.text("RULES YOU CAN TURN ON (each starts in observe)"),
    ]),
    html.ul(
      [attribute.class("home-list")],
      list.map(held.presets, fn(each) {
        let on = list.contains(turned, each.id)

        // The button asks for the opposite of what the preset is now.
        let #(words, change) = case on {
          True -> #(
            "Turn off",
            project_page.PresetTurned(each.id, project_page.Unswitched),
          )
          False -> #(
            "Turn on",
            project_page.PresetTurned(each.id, project_page.Switched),
          )
        }

        html.li([attribute.class("home-folder home-detail")], [
          html.span([attribute.class("home-folder-name")], [
            html.text(each.title),
          ]),
          html.span([attribute.class("home-folder-path")], [
            html.text(each.says),
          ]),
          // A preset that is on has a rule once the board is read again; until
          // then the row says what the rule will be.
          case on && !list.contains(offer.known_rules, each.id) {
            True ->
              html.span([attribute.class("home-card-fact")], [
                html.text(each.id <> ": starting in observe"),
              ])
            False -> element.none()
          },
          html.button(
            [
              attribute.type_("button"),
              attribute.class("home-new"),
              attribute.disabled(out),
              event.on_click(offer.source(change)),
            ],
            [html.text(words)],
          ),
        ])
      }),
    ),
  ]
}

/// The form: one box for each key, started as the value in force and keyed by the
/// revision, so a saved write refreshes the boxes.
fn settings_form(
  offer: Offer(message),
  held: settings.Settings,
) -> Element(message) {
  let value = fn(key) {
    case list.find(held.settings, fn(each) { each.key == key }) {
      Ok(found) -> string.join(found.value, " ")
      Error(Nil) -> ""
    }
  }
  let out = offer.page.composing == project_page.Sending

  keyed.div([], [
    #(
      "settings-" <> int.to_string(held.revision),
      html.form(
        [
          attribute.class("place-composer"),
          event.on("submit", settings_fields(offer.save))
            |> event.prevent_default,
        ],
        [
          sourced_box(held, "check", "Check", value("check")),
          sourced_box(held, "setup", "Setup", value("setup")),
          sourced_box(
            held,
            "max_workers",
            "Most workers at once",
            value("max_workers"),
          ),
          sourced_box(
            held,
            "protected_paths",
            "Protected paths",
            value("protected_paths"),
          ),
          sourced_box(
            held,
            "workers_on",
            "Workers run on (here, executor/workspace or pool:name/workspace)",
            value("workers_on"),
          ),
          html.div([attribute.class("cbar")], [
            html.button(
              [
                attribute.type_("submit"),
                attribute.class("place-send"),
                attribute.disabled(out),
              ],
              [html.text("Save settings")],
            ),
          ]),
        ],
      ),
    ),
  ])
}

/// One box of the settings form with where its value comes from beside the
/// label: `set for this project`, `from loom.toml` or `the default`. A key the
/// daemon did not list is drawn as the default, which is what applies to it.
fn sourced_box(
  held: settings.Settings,
  name: String,
  label: String,
  value: String,
) -> Element(message) {
  // The daemon lists a source for each key it holds, and a key it left out has
  // only the default.
  let source = case list.find(held.settings, fn(each) { each.key == name }) {
    Ok(found) -> settings.source_words(found.source)
    Error(Nil) -> settings.source_words(settings.FromDefault)
  }

  html.div([], [
    html.p([attribute.class("home-folder-path")], [
      html.text(label <> " · " <> source),
    ]),
    html.input([
      attribute.type_("text"),
      attribute.name(name),
      attribute.class("composer-typed"),
      attribute.aria_label(label),
      attribute.value(value),
      attribute.attribute("maxlength", "4096"),
      attribute.autocomplete("off"),
    ]),
  ])
}

/// One labelled box, started as the value in force.
fn box(name: String, label: String, value: String) -> Element(message) {
  html.div([], [
    html.p([attribute.class("home-folder-path")], [html.text(label)]),
    html.input([
      attribute.type_("text"),
      attribute.name(name),
      attribute.class("composer-typed"),
      attribute.aria_label(label),
      attribute.value(value),
      attribute.attribute("maxlength", "4096"),
      attribute.autocomplete("off"),
    ]),
  ])
}

/// The publishing buttons. Turning publishing on names the URL the daemon showed,
/// in the button's words, because the daemon refuses it otherwise; a project with
/// no remote draws a sentence and no button for it.
fn publishing(
  offer: Offer(message),
  held: settings.Settings,
) -> List(Element(message)) {
  let out = offer.page.composing == project_page.Sending
  let button = fn(words, how) {
    html.button(
      [
        attribute.type_("button"),
        attribute.class("home-new"),
        attribute.disabled(out),
        event.on_click(offer.publish(how)),
      ],
      [html.text(words)],
    )
  }

  [
    html.p([attribute.class("home-folder-path")], [html.text("PUBLISHING")]),
    case held.publish_url {
      Some(url) ->
        // Only the change from the state in force is offered, so the two
        // buttons are never drawn together.
        case project_page.publishing_change(held) {
          project_page.PublishOn ->
            html.p([attribute.class("home-card-fact")], [
              html.text(
                "Publishing is off. Verified branches would be pushed to "
                <> url
                <> ". ",
              ),
              button("Turn publishing on", project_page.PublishOn),
            ])
          project_page.PublishOff ->
            html.p([attribute.class("home-card-fact")], [
              html.text("Verified branches are pushed to " <> url <> ". "),
              button("Turn publishing off", project_page.PublishOff),
            ])
        }
      None ->
        html.p([attribute.class("home-empty")], [
          html.text(
            "This project has no remote, so there is nowhere to publish to.",
          ),
        ])
    },
  ]
}

/// A submit as the message that carries its one field. Any other field, a
/// repeated one or a missing one refuses the event.
fn one_field(
  name: String,
  make: fn(String) -> message,
) -> decode.Decoder(message) {
  use fields <- decode.subfield(
    ["detail", "formData"],
    decode.list(form_field()),
  )

  // The form has exactly this one field, so anything else is a forged event.
  case fields {
    [#(found, text)] if found == name -> decode.success(make(text))
    _ -> decode.failure(make(""), "request form")
  }
}

/// The settings form's submit: its five fields in order and nothing else.
fn settings_fields(make: fn(Form) -> message) -> decode.Decoder(message) {
  use fields <- decode.subfield(
    ["detail", "formData"],
    decode.list(form_field()),
  )

  // The form has exactly these five fields, in this order.
  case fields {
    [
      #("check", check),
      #("setup", setup),
      #("max_workers", workers),
      #("protected_paths", paths),
      #("workers_on", place),
    ] ->
      decode.success(
        make(project_page.Form(check, setup, workers, paths, place)),
      )
    _ ->
      decode.failure(
        make(project_page.Form("", "", "", "", "")),
        "settings form",
      )
  }
}

fn form_field() -> decode.Decoder(#(String, String)) {
  use name <- decode.field(0, decode.string)
  use value <- decode.field(1, decode.string)
  decode.success(#(name, value))
}
