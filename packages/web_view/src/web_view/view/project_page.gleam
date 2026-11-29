//// A project's page (protocol-change/106, the addendum on the project page).
////
//// The page is the centre while one project is open. From the top it shows the
//// project's router and what it decided lately, a composer that posts a request
//// to the router, the project's tickets by stage with the worker each one has,
//// and the project's own settings with the form that changes them. It decides
//// nothing: `web_view/project_page` holds the state and the rules, and every
//// button carries a message the server built from a board it holds.
////
//// ## What is drawn
////
//// Every word the daemon sent, a ticket's title, a decision's actor, a command in
//// a setting, is a text node. A decision is drawn from the fixed sentences of
//// `session_view/project_board.decision_words`, which carry the ticket's id and
//// never a trigger's text. The two forms accept exactly their fields: the
//// composer one (`request`), and the settings form four (`check`, `setup`,
//// `max_workers`, `protected_paths`). The settings form is keyed by the revision
//// read, so a saved write refreshes the boxes and a refused one keeps the text.
////
//// ## Flow
////
//// `view` → `router_panel` → `composer` → `tickets` → `settings`
////
//// 1. `view` lays out the back button, the heading and the notice.
//// 2. `router_panel` draws the router's state, the way to its session and its
////    recent decisions.
//// 3. `composer` draws the request box.
//// 4. `tickets` draws the stage groups, or the line that says how many of the
////    project's tickets the board shows.
//// 5. `settings` draws each key with where its value came from, the form, and the
////    publishing buttons.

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
import session_view/project_settings_view as settings
import web_view/project_page.{type Form, type Page, type Publishing, type Source}
import web_view/projects.{type Loaded}

/// What the page is given to draw.
pub type Offer(message) {
  Offer(
    /// The page's own state.
    page: Page,
    /// The project as the board read gave it, which holds the router's session.
    loaded: Loaded,
    /// The time of the last read, in Unix milliseconds, which ages count from.
    now: Int,
    /// The message a ticket's button sends, given the ticket's id.
    open_ticket: fn(String) -> message,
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
  )
}

/// The sources section's offer, from the page's.
fn sources_offer(offer: Offer(message)) -> SourcesOffer(message) {
  SourcesOffer(
    settings: offer.page.settings,
    composing: offer.page.composing,
    source: offer.source,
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
  )
}

/// The page.
///
/// ## Examples
///
/// ```gleam
/// // project_page_view.view(offer)
/// ```
pub fn view(offer: Offer(message)) -> Element(message) {
  html.section(
    [
      attribute.class("home-group"),
      attribute.class("home-project-page"),
      attribute.aria_label("Project"),
    ],
    list.flatten([
      [
        html.div([attribute.class("home-group-head")], [
          html.button(
            [
              attribute.type_("button"),
              attribute.class("home-new"),
              event.on_click(offer.back),
            ],
            [html.text("Back")],
          ),
          html.h3([attribute.class("home-workspace")], [
            html.text(offer.loaded.workspace),
          ]),
        ]),
      ],
      noticed(offer.page.notice),
      router_panel(offer),
      composer(offer),
      tickets(offer),
      sources_section(sources_offer(offer)),
      rules_section(rules_offer(offer)),
      settings(offer),
    ]),
  )
}

/// What the page last said.
fn noticed(notice: Option(project_page.Note)) -> List(Element(message)) {
  case notice {
    None -> []
    Some(project_page.Told(words)) -> [
      html.p([attribute.class("home-note")], [html.text(words)]),
    ]
    Some(project_page.Refusal(words)) -> [
      html.p([attribute.class("home-note"), attribute.class("refused")], [
        html.text(words),
      ]),
    ]
  }
}

/// The router: whether a batch is out with it, the way to its session and what
/// it decided lately. A daemon that predates the read says nothing of the
/// router's state or its decisions, and the panel says so and keeps the button.
fn router_panel(offer: Offer(message)) -> List(Element(message)) {
  // The router's state is worded when the board carries it.
  let found = case offer.loaded.board {
    Some(held) -> Some(held)
    None -> None
  }

  [
    html.p([attribute.class("home-folder-path")], [html.text("ROUTER")]),
    html.p([attribute.class("home-card-fact")], [
      html.text(case option.then(found, fn(held) { held.router }) {
        Some(state) -> router_words(state)
        None -> "The daemon did not report the router's state."
      }),
    ]),
    case offer.open_router {
      Some(press) ->
        html.p([attribute.class("home-folder-path")], [
          html.button(
            [
              attribute.type_("button"),
              attribute.class("home-new"),
              event.on_click(press),
            ],
            [html.text("Open the router's session")],
          ),
        ])
      None -> element.none()
    },
    decisions(offer, found),
  ]
}

/// The router's state in a sentence.
fn router_words(state: board.Router) -> String {
  // The phase decides how the router's state is worded.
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

/// What the router decided about the triggers it was given, newest first, as the
/// daemon records it: which trigger became which ticket, or was declined, with
/// its reason. A trigger is never drawn by its text.
fn decisions(
  offer: Offer(message),
  found: Option(board.Board),
) -> Element(message) {
  case option.map(found, fn(held) { held.decisions }) {
    None | Some([]) ->
      html.p([attribute.class("home-empty")], [
        html.text("The router has decided nothing yet."),
      ])
    Some(rows) ->
      keyed.ul(
        [attribute.class("home-list")],
        list.map(rows, fn(each) { #(each.trigger, decision(offer, each)) }),
      )
  }
}

/// One decision: the sentence, which says who decided, then how long ago the
/// trigger arrived.
fn decision(offer: Offer(message), each: board.Decision) -> Element(message) {
  html.li([attribute.class("home-folder")], [
    html.span([attribute.class("home-folder-name")], [
      html.text(board.decision_words(each)),
    ]),
    html.span([attribute.class("home-folder-path")], [
      html.text(board.age_words(each.at_ms, offer.now)),
    ]),
  ])
}

/// The request box and its button. The box is keyed by how many requests the page
/// has sent, so a recorded request leaves an empty box.
fn composer(offer: Offer(message)) -> List(Element(message)) {
  let out = offer.page.composing == project_page.Sending

  [
    html.p([attribute.class("home-folder-path")], [html.text("REQUEST")]),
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
  ]
}

/// The tickets by stage, most urgent first, each as a button with its stage's
/// worker. When the board holds more tickets than its first page, a line says how
/// many it shows, because the rest are the quieter ones.
fn tickets(offer: Offer(message)) -> List(Element(message)) {
  case offer.loaded.board {
    None -> [
      html.p([attribute.class("home-empty")], [
        html.text("This project's board could not be read."),
      ]),
    ]
    Some(held) ->
      list.flatten([
        [html.p([attribute.class("home-folder-path")], [html.text("TICKETS")])],
        case held.tickets {
          [] -> [
            html.p([attribute.class("home-empty")], [
              html.text("No ticket yet."),
            ]),
          ]
          rows ->
            list.map(board.groups(board.ordered(rows)), fn(stage) {
              group(offer, stage)
            })
        },
        shown_of(held),
      ])
  }
}

/// "Showing N of M" when the board holds more than it shows.
fn shown_of(held: board.Board) -> List(Element(message)) {
  let shown = list.length(held.tickets)

  // A board that holds more than it shows says how many it shows.
  case held.total > shown {
    True -> [
      html.p([attribute.class("home-empty")], [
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
      list.map(stage.tickets, fn(each) { #(each.id, ticket_row(offer, each)) }),
    ),
  ])
}

/// One ticket as a button: its title, its age and the state of its worker.
fn ticket_row(offer: Offer(message), each: board.Ticket) -> Element(message) {
  html.li([attribute.class("home-folder")], [
    html.button(
      [
        attribute.type_("button"),
        attribute.class("home-ticket"),
        event.on_click(offer.open_ticket(each.id)),
      ],
      [
        html.span([attribute.class("home-folder-name")], [
          html.text(board.title_words(each)),
        ]),
        html.span([attribute.class("home-folder-path")], [
          html.text(
            board.age_words(each.opened_ms, offer.now) <> " · " <> worker(each),
          ),
        ]),
      ],
    ),
  ])
}

/// What the ticket's worker is, in the daemon's words: its stage says whether it
/// works, waits or has gone, and a ticket with no session has no worker yet.
fn worker(each: board.Ticket) -> String {
  case each.session {
    Some(_) -> "worker " <> board.stage_word(each.stage)
    None -> "no worker yet"
  }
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
    project_page.Held(held) ->
      list.flatten([
        [html.p([attribute.class("home-folder-path")], [html.text("SETTINGS")])],
        [
          html.ul(
            [attribute.class("home-list")],
            list.filter(held.settings, fn(each) { !source_key(each.key) })
              |> list.map(fn(each) {
                html.li([attribute.class("home-folder home-detail")], [
                  html.span([attribute.class("home-folder-name")], [
                    html.text(each.key <> ": " <> settings.value_text(each)),
                  ]),
                  html.span([attribute.class("home-folder-path")], [
                    html.text(settings.source_words(each.source)),
                  ]),
                ])
              }),
          ),
        ],
        [settings_form(offer, held)],
        publishing(offer, held),
      ])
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

  // The first press asks, with the cost in the question, and the second runs.
  let verdict = case offer.confirming == Some(each.name) {
    True ->
      html.span([attribute.class("home-card-fact")], [
        html.text(project_page.verdict_question(each.name, each.labelled)),
        press("Run it", offer.govern(projects.Verdict(each.name))),
        press("Cancel", offer.verdict_keep),
      ])
    False -> press("Run a live verdict", offer.verdict_ask(each.name))
  }

  html.li([attribute.class("home-folder home-detail")], [
    html.span([attribute.class("home-folder-name")], [
      html.text(board.rule_words(each)),
    ]),
    mode("off"),
    mode("observe"),
    mode("auto"),
    press("Label its triggers", offer.govern(projects.ReadLabels(each.name))),
    verdict,
  ])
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

/// The keys the GitHub section draws, which the general list leaves out.
fn source_key(key: String) -> Bool {
  key == "github" || key == "github_allow" || key == "presets"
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
            ..presets(offer, held, turned, out)
          ]
        },
      ])
    }
  }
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
          box(
            "allow",
            "Logins whose issues and comments may start work. Name at least one: Loom posts as your own login, so your own comments are skipped and a blank list admits no one.",
            string.join(allowed, " "),
          ),
          html.div([attribute.class("cbar")], [
            html.button(
              [
                attribute.type_("submit"),
                attribute.class("place-send"),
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
          event.on("submit", four_fields(offer.save)) |> event.prevent_default,
        ],
        [
          box("check", "Check", value("check")),
          box("setup", "Setup", value("setup")),
          box("max_workers", "Most workers at once", value("max_workers")),
          box("protected_paths", "Protected paths", value("protected_paths")),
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
        html.p([attribute.class("home-card-fact")], [
          html.text("Verified branches would be pushed to " <> url <> ". "),
          button("Turn publishing on", project_page.PublishOn),
          button("Turn publishing off", project_page.PublishOff),
        ])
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

/// The settings form's submit: its four fields in order and nothing else.
fn four_fields(make: fn(Form) -> message) -> decode.Decoder(message) {
  use fields <- decode.subfield(
    ["detail", "formData"],
    decode.list(form_field()),
  )

  // The form has exactly these four fields, in this order.
  case fields {
    [
      #("check", check),
      #("setup", setup),
      #("max_workers", workers),
      #("protected_paths", paths),
    ] -> decode.success(make(project_page.Form(check, setup, workers, paths)))
    _ ->
      decode.failure(make(project_page.Form("", "", "", "")), "settings form")
  }
}

fn form_field() -> decode.Decoder(#(String, String)) {
  use name <- decode.field(0, decode.string)
  use value <- decode.field(1, decode.string)
  decode.success(#(name, value))
}
