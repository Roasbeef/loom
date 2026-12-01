//// Draws the Insights page: the sessions that have something to show as cards
//// in a grid, the sessions that do not as one row of reasons, and the page's own
//// controls (docs/design-notes/session-insights.md, section 9.1).
////
//// The page keeps a small state of its own: which session the filter shows, the
//// one card that is open, whether Open now is on, how much of each Open now list
//// is shown, the reader's line marks and whether the confirmation is asking.
//// `update` is a pure function of that state and one message, and it sends
//// nothing: a mark changes this state only, and the one thing that leaves the
//// page is the `Event` a confirmation returns, carrying exactly the points it was
//// given.
////
//// ## Flow
////
//// `view` → `header` → `strip_view` → `cards` → `session_card` → `block_view` →
//// `card_view`
////
//// 1. `header` is the title, the filter, the Open now button and "Mark all
////    caught up". `strip_view` is Open now, drawn only when it is on and no
////    filter is chosen.
//// 2. `cards` draws each session's own card through `session_card`: its head
////    line, what needs the reader (Loom's own records, as text and links), and
////    the row's groups through `block_view`. `others` draws the one row of the
////    sessions that have no card, each with its reason.
//// 3. `card_view` draws one card. Opening it shows its sources and the three
////    marks. Nothing here decides anything: an ask's options are plain text, and
////    the only controls that leave the page are the two links, "Open the ask"
////    and "Open the session".
////
//// ## What is session text
////
//// Names, workspaces, cards, quotes, asks and source records are session text.
//// Each is drawn as a text node, and none is an attribute, a class or a key. A
//// card's id is only ever sent back in a message.

import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set.{type Set}
import lustre/attribute.{type Attribute}
import lustre/element.{type Element}
import lustre/element/html
import lustre/event
import lustre/server_component
import session_view/insight/card
import session_view/insight/open_now
import web_view/insights_feed.{type Card, type LineMark, type Row, type Sources}
import web_view/insights_rule as rule
import web_view/session_brief

/// Which sessions the page shows.
pub type Filter {
  AllSessions
  OneSession(session: String)
}

/// Whether the Open now strip is on. It starts off at every width.
pub type Now {
  NowOff
  NowOn
}

/// How much of a model-written Open now list is shown.
pub type Shown {
  FirstThree
  Every
}

/// Which Open now list a "Show all" opens.
pub type Which {
  WaitingList
  ProblemList
}

/// Whether the confirmation of "Mark all caught up" is open.
pub type Confirm {
  NotAsking
  Asking
}

/// The page's own state.
pub type State {
  State(
    filter: Filter,
    /// The one open card, anywhere on the page.
    open_card: Option(rule.CardKey),
    /// The one open session of the row of others.
    open_other: Option(String),
    now: Now,
    waiting: Shown,
    problems: Shown,
    /// The reader's marks on lines, set on this page. A cleared mark is
    /// `None`, which hides the mark the daemon sent.
    marks: Dict(rule.CardKey, Option(LineMark)),
    confirm: Confirm,
    /// The sessions whose fold of older cards is open.
    folds: Set(String),
  )
}

/// What the page draws from: the plan, and the source records that were read
/// for each card that was opened.
pub type Page {
  Page(plan: rule.Plan, sources: Dict(rule.CardKey, Sources))
}

/// Each thing a person can do on the page.
pub type Message {
  FilterChosen(Filter)
  CardToggled(rule.CardKey)
  CardMarked(rule.CardKey, LineMark)
  NowToggled
  ListExpanded(Which)
  LineOpened(rule.CardKey)
  OtherToggled(String)
  FoldToggled(String)
  MarkAllAsked
  MarkAllCancelled
  MarkAllConfirmed(List(rule.Marking))
  AskOpened(String)
  SessionOpened(String)
}

/// What leaves the page. A press of "Mark all caught up" is the only one that
/// writes anything, and it carries the marks and views that were drawn.
pub type Event {
  CaughtUp(marks: List(rule.Marking))
  AskRequested(session: String)
  SessionRequested(session: String)
}

/// Whether a modifier key is held.
pub type Modifier {
  NoModifier
  Modified
}

/// Where a key was pressed.
pub type Target {
  NotText
  InText
}

/// A key press, as far as the marks care.
pub type Press {
  Press(key: String, modifier: Modifier, target: Target)
}

/// Whether a control is on, for the attribute that says so.
type Mood {
  Chosen
  Unchosen
}

/// The page when it opens: every session, no card open, Open now off.
///
/// ## Examples
///
/// ```gleam
/// assert insights_view.initial().now == insights_view.NowOff
/// ```
pub fn initial() -> State {
  State(
    filter: AllSessions,
    open_card: None,
    open_other: None,
    now: NowOff,
    waiting: FirstThree,
    problems: FirstThree,
    marks: dict.new(),
    confirm: NotAsking,
    folds: set.new(),
  )
}

/// The source records read for cards, by card.
///
/// ## Examples
///
/// ```gleam
/// assert insights_view.sources_by_key([]) == dict.new()
/// ```
pub fn sources_by_key(read: List(Sources)) -> Dict(rule.CardKey, Sources) {
  dict.from_list(
    list.map(read, fn(sources) {
      #(rule.CardKey(sources.session, sources.id), sources)
    }),
  )
}

/// The reader's mark on a card: the one set on this page, which may be a clear,
/// else the one the daemon sent.
///
/// ## Examples
///
/// ```gleam
/// assert insights_view.mark_of(insights_view.initial(), key, None) == None
/// ```
pub fn mark_of(
  state: State,
  key: rule.CardKey,
  sent: Option(LineMark),
) -> Option(LineMark) {
  case dict.get(state.marks, key) {
    Ok(set_here) -> set_here
    Error(Nil) -> sent
  }
}

/// Moves the page by one message. A mark, a filter or a fold changes this state
/// and sends nothing. A confirmation returns the one event that writes, and only
/// while it is asking.
///
/// ## Examples
///
/// ```gleam
/// let #(state, event) = insights_view.update(insights_view.initial(), insights_view.NowToggled)
/// assert state.now == insights_view.NowOn
/// assert event == None
/// ```
pub fn update(state: State, message: Message) -> #(State, Option(Event)) {
  case message {
    FilterChosen(filter) -> #(
      State(..state, filter:, open_card: None, open_other: None),
      None,
    )
    CardToggled(key) -> #(
      State(..state, open_card: toggled(state.open_card, key)),
      None,
    )
    CardMarked(key, mark) -> #(
      State(..state, marks: marked(state.marks, key, mark)),
      None,
    )
    NowToggled -> #(State(..state, now: flipped(state.now)), None)
    ListExpanded(WaitingList) -> #(State(..state, waiting: Every), None)
    ListExpanded(ProblemList) -> #(State(..state, problems: Every), None)
    LineOpened(key) -> #(State(..state, open_card: Some(key)), None)
    OtherToggled(session) -> #(
      State(..state, open_other: toggled(state.open_other, session)),
      None,
    )
    FoldToggled(session) -> #(
      State(..state, folds: folded(state.folds, session)),
      None,
    )
    MarkAllAsked -> #(State(..state, confirm: Asking), None)
    MarkAllCancelled -> #(State(..state, confirm: NotAsking), None)
    MarkAllConfirmed(marks) -> confirmed(state, marks)
    AskOpened(session) -> #(state, Some(AskRequested(session)))
    SessionOpened(session) -> #(state, Some(SessionRequested(session)))
  }
}

/// An open item that is pressed again closes, and any other replaces it.
fn toggled(open: Option(a), item: a) -> Option(a) {
  case open == Some(item) {
    True -> None
    False -> Some(item)
  }
}

/// A mark pressed again clears it.
fn marked(
  marks: Dict(rule.CardKey, Option(LineMark)),
  key: rule.CardKey,
  mark: LineMark,
) -> Dict(rule.CardKey, Option(LineMark)) {
  case dict.get(marks, key) {
    Ok(Some(held)) if held == mark -> dict.insert(marks, key, None)
    Ok(_) | Error(Nil) -> dict.insert(marks, key, Some(mark))
  }
}

/// Open now's other state.
fn flipped(now: Now) -> Now {
  case now {
    NowOff -> NowOn
    NowOn -> NowOff
  }
}

/// A fold's other state.
fn folded(folds: Set(String), session: String) -> Set(String) {
  case set.contains(folds, session) {
    True -> set.delete(folds, session)
    False -> set.insert(folds, session)
  }
}

/// A confirmation that was asked for sends the marks it was given, once.
fn confirmed(
  state: State,
  marks: List(rule.Marking),
) -> #(State, Option(Event)) {
  case state.confirm {
    Asking -> #(State(..state, confirm: NotAsking), Some(CaughtUp(marks)))
    NotAsking -> #(state, None)
  }
}

/// What a key press does on a focused card: U, N and W mark it, unless a
/// modifier is held or the press is in a text field.
///
/// ## Examples
///
/// ```gleam
/// let press = insights_view.Press("u", insights_view.NoModifier, insights_view.NotText)
/// assert insights_view.key_message(key, press) == Some(insights_view.CardMarked(key, insights_feed.Useful))
/// ```
pub fn key_message(key: rule.CardKey, press: Press) -> Option(Message) {
  case press.modifier, press.target {
    Modified, _ | _, InText -> None
    NoModifier, NotText ->
      case string_lower(press.key) {
        "u" -> Some(CardMarked(key, insights_feed.Useful))
        "n" -> Some(CardMarked(key, insights_feed.Noise))
        "w" -> Some(CardMarked(key, insights_feed.Wrong))
        _ -> None
      }
  }
}

/// A key in lower case.
fn string_lower(key: String) -> String {
  case key {
    "U" -> "u"
    "N" -> "n"
    "W" -> "w"
    other -> other
  }
}

// --- the page ---------------------------------------------------------------

/// The page.
///
/// ## Examples
///
/// ```gleam
/// // insights_view.view(Page(plan, dict.new()), insights_view.initial())
/// ```
pub fn view(page: Page, state: State) -> Element(Message) {
  let plan = page.plan
  let strip = rule.strip(plan)

  html.section(
    [
      attribute.class("insights"),
      attribute.attribute("aria-labelledby", "insights-title"),
    ],
    [
      header(plan, state, rule.strip_count(strip)),
      strip_view(strip, state),
      confirmation(plan, state),
      cards(page, state),
      others(plan, state),
      empty(plan),
    ],
  )
}

/// The title, what was not counted, and the controls.
fn header(plan: rule.Plan, state: State, lines: Int) -> Element(Message) {
  html.header([attribute.class("insights-head")], [
    html.h1([attribute.id("insights-title")], [
      html.text(rule.title_words(plan.title)),
    ]),
    html.p([attribute.class("insights-sub")], [
      html.text(counted_words(plan.not_counted, plan.unloaded)),
    ]),
    html.div([attribute.class("insights-tools")], [
      filter(plan, state),
      html.button(
        [
          attribute.class("insights-now"),
          attribute.type_("button"),
          pressed(case state.now {
            NowOn -> Chosen
            NowOff -> Unchosen
          }),
          event.on_click(NowToggled),
        ],
        [
          html.text("Open now "),
          html.span([attribute.class("insights-count")], [
            html.text(int.to_string(lines)),
          ]),
        ],
      ),
      html.button(
        [
          attribute.class("insights-markall"),
          attribute.type_("button"),
          event.on_click(MarkAllAsked),
        ],
        [html.text("Mark all caught up")],
      ),
    ]),
  ])
}

/// What was not counted and what is still loading, as one quiet line.
fn counted_words(not_counted: Int, unloaded: Int) -> String {
  // Nothing is said when every session was counted.
  let counted = case not_counted {
    0 -> ""
    1 -> "1 session was not counted because it has no mark. "
    count ->
      int.to_string(count)
      <> " sessions were not counted because they have no mark. "
  }

  // Nothing is said when every session has loaded.
  let loading = case unloaded {
    0 -> ""
    1 -> "1 session is still loading."
    count -> int.to_string(count) <> " sessions are still loading."
  }

  counted <> loading
}

/// The filter: "All sessions" first, then every session, cards and others.
fn filter(plan: rule.Plan, state: State) -> Element(Message) {
  let known =
    list.append(
      list.map(plan.cards, fn(session) { session.known }),
      list.map(plan.others, fn(other) { other.known }),
    )

  html.div(
    [
      attribute.class("insights-filter"),
      attribute.attribute("role", "group"),
      attribute.attribute("aria-label", "Filter by session"),
    ],
    [
      filter_button(
        "All sessions",
        AllSessions,
        mood(state.filter, AllSessions),
      ),
      ..list.map(known, fn(known) {
        filter_button(
          session_brief.untrusted_text(known.name),
          OneSession(known.session),
          mood(state.filter, OneSession(known.session)),
        )
      })
    ],
  )
}

/// One filter button.
fn filter_button(
  words: String,
  filter: Filter,
  state: Mood,
) -> Element(Message) {
  html.button(
    [
      attribute.class("insights-filter-button"),
      attribute.type_("button"),
      pressed(state),
      event.on_click(FilterChosen(filter)),
    ],
    [html.text(words)],
  )
}

/// `Chosen` when two values are equal.
fn mood(a: a, b: a) -> Mood {
  case a == b {
    True -> Chosen
    False -> Unchosen
  }
}

/// The attribute that says a toggle is on.
fn pressed(state: Mood) -> Attribute(Message) {
  attribute.attribute("aria-pressed", case state {
    Chosen -> "true"
    Unchosen -> "false"
  })
}

/// The attribute that says a disclosure is open.
fn expanded(state: Mood) -> Attribute(Message) {
  attribute.attribute("aria-expanded", case state {
    Chosen -> "true"
    Unchosen -> "false"
  })
}

/// Whether the filter shows a session.
fn shown(filter: Filter, session: String) -> Bool {
  case filter {
    AllSessions -> True
    OneSession(only) -> only == session
  }
}

// --- Open now ---------------------------------------------------------------

/// The strip, only when it is on and no filter is chosen.
fn strip_view(strip: rule.Strip, state: State) -> Element(Message) {
  case state.now, state.filter {
    NowOn, AllSessions ->
      html.section(
        [
          attribute.class("insights-strip"),
          attribute.attribute("aria-label", "Open now"),
        ],
        list.flatten([
          [html.h2([], [html.text("Open now")])],
          records_list(strip.records),
          lines_list(
            "May be waiting on you",
            strip.waiting,
            state.waiting,
            WaitingList,
          ),
          lines_list(
            "Open blockers and caveats",
            strip.problems,
            state.problems,
            ProblemList,
          ),
          left_out_note(strip.left_out),
        ]),
      )
    NowOff, _ | NowOn, OneSession(_) -> element.none()
  }
}

/// Loom's own lines, never cut.
fn records_list(records: List(rule.RecordLine)) -> List(Element(Message)) {
  case records {
    [] -> []
    _ -> [
      html.h3([], [html.text("Needs you")]),
      html.ul(
        [attribute.class("insights-list")],
        list.map(records, record_line),
      ),
    ]
  }
}

/// One of Loom's own lines and its link.
fn record_line(line: rule.RecordLine) -> Element(Message) {
  let name = session_brief.untrusted_text(line.name)

  html.li([attribute.class("insights-line")], case line.what {
    rule.AskOpen(head) -> [
      html.span([], [
        html.text(name <> ": " <> session_brief.untrusted_text(head)),
      ]),
      link("Open the ask", AskOpened(line.session)),
    ]
    rule.ApprovalsWaiting(count) -> [
      html.span([], [
        html.text(
          name
          <> ": "
          <> plural(count, "approval is", "approvals are")
          <> " waiting",
        ),
      ]),
      link("Open the session", SessionOpened(line.session)),
    ]
    rule.StrandsStuck(count) -> [
      html.span([], [
        html.text(
          name <> ": " <> plural(count, "strand is", "strands are") <> " stuck",
        ),
      ]),
      link("Open the session", SessionOpened(line.session)),
    ]
    rule.RunStopped -> [
      html.span([], [html.text(name <> ": " <> rule.stopped_words)]),
      link("Open the session", SessionOpened(line.session)),
    ]
  })
}

/// A count and its noun.
fn plural(count: Int, one: String, many: String) -> String {
  case count {
    1 -> "1 " <> one
    _ -> int.to_string(count) <> " " <> many
  }
}

/// A model-written list: three lines, then "Show all".
fn lines_list(
  title: String,
  lines: List(rule.Line),
  shown: Shown,
  which: Which,
) -> List(Element(Message)) {
  // An empty list draws no heading, so the strip has no empty section.
  case lines {
    [] -> []
    _ -> {
      // The shared limit decides how many model-written lines show at first.
      let cut = case shown {
        FirstThree -> list.take(lines, open_now.shown_most)
        Every -> lines
      }

      let more = show_all(lines, cut, which)

      [
        html.h3([], [html.text(title)]),
        html.ul(
          [attribute.class("insights-list")],
          list.map(cut, fn(line) {
            html.li([], [
              html.button(
                [
                  attribute.class("insights-line"),
                  attribute.type_("button"),
                  event.on_click(LineOpened(line.key)),
                ],
                [
                  html.text(
                    session_brief.untrusted_text(line.session)
                    <> ": "
                    <> kind_words(line.kind)
                    <> ", "
                    <> session_brief.untrusted_text(line.words),
                  ),
                ],
              ),
            ])
          }),
        ),
        ..more
      ]
    }
  }
}

/// The "Show all" button of a list that has more lines than it shows, and
/// nothing for a list that shows them all.
fn show_all(
  lines: List(rule.Line),
  cut: List(rule.Line),
  which: Which,
) -> List(Element(Message)) {
  // The button is offered only while some line is still cut.
  case list.length(lines) > list.length(cut) {
    True -> [
      html.button(
        [
          attribute.class("insights-showall"),
          attribute.type_("button"),
          event.on_click(ListExpanded(which)),
        ],
        [html.text("Show all")],
      ),
    ]
    False -> []
  }
}

/// How many open problems the replies left out.
fn left_out_note(count: Int) -> List(Element(Message)) {
  case count {
    0 -> []
    1 -> [
      html.p([attribute.class("insights-note")], [
        html.text("1 open problem was left out of the cards read so far."),
      ]),
    ]
    _ -> [
      html.p([attribute.class("insights-note")], [
        html.text(
          int.to_string(count)
          <> " open problems were left out of the cards read so far.",
        ),
      ]),
    ]
  }
}

// --- Mark all caught up -----------------------------------------------------

/// The confirmation: each session and the point it would be marked up to, and
/// each skipped session with its reason. It never depends on the filter.
fn confirmation(plan: rule.Plan, state: State) -> Element(Message) {
  // The confirmation is drawn only while the reader has asked for it.
  case state.confirm {
    NotAsking -> element.none()
    Asking -> {
      let found = rule.confirmation(plan)

      html.div(
        [
          attribute.class("insights-confirm"),
          attribute.attribute("role", "dialog"),
          attribute.attribute("aria-labelledby", "insights-confirm-title"),
        ],
        [
          html.h2([attribute.id("insights-confirm-title")], [
            html.text("Mark all caught up"),
          ]),
          html.p([], [
            html.text(
              "Each session below is marked as caught up to the point shown. A skipped session is not changed.",
            ),
          ]),
          html.ul(
            [attribute.class("insights-list")],
            list.map(found.marks, fn(marking) {
              html.li([], [
                html.text(
                  session_brief.untrusted_text(marking.name)
                  <> ": up to "
                  <> rule.utc_words(marking.mark_to.at),
                ),
              ])
            }),
          ),
          skipped_list(found.skipped),
          confirm_buttons(found),
        ],
      )
    }
  }
}

/// The skipped sessions, when there are some.
fn skipped_list(skipped: List(rule.Skipped)) -> Element(Message) {
  case skipped {
    [] -> element.none()
    _ ->
      html.div([], [
        html.h3([], [html.text("Skipped")]),
        html.ul(
          [attribute.class("insights-list")],
          list.map(skipped, fn(one) {
            html.li([], [
              html.text(
                session_brief.untrusted_text(one.name) <> ": " <> one.reason,
              ),
            ])
          }),
        ),
      ])
  }
}

/// Confirm and Cancel. Confirm is drawn only when some session can be marked.
fn confirm_buttons(found: rule.Confirmation) -> Element(Message) {
  // With nothing to mark, the page says so and offers no button that sends.
  let confirm = case found.marks {
    [] -> html.p([], [html.text("No session can be marked now.")])
    marks ->
      html.button(
        [
          attribute.class("insights-confirm-yes"),
          attribute.type_("button"),
          event.on_click(MarkAllConfirmed(marks)),
        ],
        [html.text("Mark these caught up")],
      )
  }

  html.div([attribute.class("insights-actions")], [
    confirm,
    html.button(
      [
        attribute.class("insights-confirm-no"),
        attribute.type_("button"),
        event.on_click(MarkAllCancelled),
      ],
      [html.text("Cancel")],
    ),
  ])
}

// --- the cards --------------------------------------------------------------

/// The grid of session cards the filter shows.
fn cards(page: Page, state: State) -> Element(Message) {
  let drawn =
    list.filter(page.plan.cards, fn(session) {
      shown(state.filter, session.known.session)
    })

  html.div(
    [attribute.class("insights-grid")],
    list.map(drawn, fn(session) { session_card(page, state, session) }),
  )
}

/// One session's card.
fn session_card(
  page: Page,
  state: State,
  session: rule.Session,
) -> Element(Message) {
  html.article([attribute.class("insights-session")], [
    session_head(session),
    needs_view(session),
    reading_view(page, state, session),
  ])
}

/// The session's name, workspace, state, what its cards cover and its new count.
fn session_head(session: rule.Session) -> Element(Message) {
  let known = session.known

  html.header([attribute.class("insights-session-head")], [
    html.h2([], [html.text(session_brief.untrusted_text(known.name))]),
    html.p([attribute.class("insights-meta")], [
      html.text(
        session_brief.untrusted_text(known.workspace)
        <> " · "
        <> rule.run_words(session.needs.run),
      ),
    ]),
    head_line(session.head, rule.needs_words(session.needs)),
  ])
}

/// What a head says: when its cards cover to, how many records are newer, and
/// the new count. A session with no mark says "Not caught up yet" and never 0.
fn head_line(
  head: Option(insights_feed.Head),
  needs: Option(String),
) -> Element(Message) {
  // A session with no head has nothing to say about what its cards cover.
  let words = case head {
    Some(head) ->
      list.filter_map(
        [
          option.to_result(rule.covers_words(head), Nil),
          option.to_result(rule.newer_words(head), Nil),
          Ok(rule.new_words(head)),
        ],
        fn(found) { found },
      )
    None -> []
  }

  html.p(
    [attribute.class("insights-lines")],
    list.map(
      list.append(words, case needs {
        Some(words) -> [words]
        None -> []
      }),
      fn(part) {
        html.span([attribute.class("insights-fact")], [html.text(part)])
      },
    ),
  )
}

/// What needs the reader, from Loom's own records: asks as text with a link,
/// approvals and stuck strands with a link, and a stopped run.
fn needs_view(session: rule.Session) -> Element(Message) {
  let needs = session.needs
  let id = session.known.session
  let pieces =
    list.flatten([
      list.map(needs.asks, fn(ask) { ask_view(id, ask) }),
      count_view(needs.approvals, "approval is", "approvals are", "waiting", id),
      count_view(needs.stuck, "strand is", "strands are", "stuck", id),
      case needs.run {
        rule.Stopped -> [
          html.div([attribute.class("insights-need")], [
            html.h3([], [html.text("Stopped")]),
            html.p([], [html.text(rule.stopped_words)]),
            link("Open the session", SessionOpened(id)),
          ]),
        ]
        rule.Running | rule.Idle | rule.Saved -> []
      },
    ])

  // A session that needs nothing draws no section, so nothing says it needs
  // nothing.
  case pieces {
    [] -> element.none()
    _ ->
      html.section(
        [
          attribute.class("insights-needs"),
          attribute.attribute("aria-label", "Needs you"),
        ],
        [html.h3([], [html.text("Needs you")]), ..pieces],
      )
  }
}

/// An open ask. Its options are plain text, never buttons, because the feed
/// decides nothing.
fn ask_view(session: String, ask: rule.Ask) -> Element(Message) {
  html.div([attribute.class("insights-need")], [
    html.p([attribute.class("insights-ask")], [
      html.text(session_brief.untrusted_text(ask.head)),
    ]),
    case ask.options {
      [] -> element.none()
      options ->
        html.ul(
          [attribute.class("insights-options")],
          list.map(options, fn(option) {
            html.li([], [html.text(session_brief.untrusted_text(option))])
          }),
        )
    },
    case ask.recommended {
      Some(words) ->
        html.p([attribute.class("insights-note")], [
          html.text("Recommended: " <> session_brief.untrusted_text(words)),
        ])
      None -> element.none()
    },
    link("Open the ask", AskOpened(session)),
  ])
}

/// A count of approvals or stuck strands, with its link, or nothing for none.
fn count_view(
  count: Int,
  one: String,
  many: String,
  what: String,
  session: String,
) -> List(Element(Message)) {
  case count {
    0 -> []
    _ -> [
      html.div([attribute.class("insights-need")], [
        html.p([], [html.text(plural(count, one, many) <> " " <> what)]),
        link("Open the session", SessionOpened(session)),
      ]),
    ]
  }
}

/// The only control that leaves the feed: a link to where the decision is made.
fn link(words: String, message: Message) -> Element(Message) {
  html.button(
    [
      attribute.class("insights-link"),
      attribute.type_("button"),
      event.on_click(message),
    ],
    [html.text(words)],
  )
}

/// What a card's row holds.
fn reading_view(
  page: Page,
  state: State,
  session: rule.Session,
) -> Element(Message) {
  case session.reading {
    rule.Cards(row) -> row_view(page, state, session.known.session, row)
    rule.Loading ->
      html.p([attribute.class("insights-note")], [
        html.text("The cards are loading."),
      ])
    rule.ReadFailed ->
      html.p([attribute.class("insights-note")], [
        html.text("The cards could not be read."),
      ])
    rule.NoInsights(reason) ->
      html.p([attribute.class("insights-note")], [
        html.text(rule.reason_words(reason)),
      ])
  }
}

/// A row's groups, its note if it lost something, and its fold.
fn row_view(
  page: Page,
  state: State,
  session: String,
  row: Row,
) -> Element(Message) {
  let layout = rule.layout(row)

  html.div([attribute.class("insights-row")], [
    case row.completeness {
      insights_feed.Complete -> element.none()
      insights_feed.Incomplete ->
        html.p([attribute.class("insights-note")], [
          html.text("Some cards could not be read."),
        ])
    },
    ..list.append(
      list.map(layout.blocks, fn(block) {
        block_view(page, state, session, row, block)
      }),
      [fold_view(page, state, session, row, layout.before)],
    )
  ])
}

/// One group: its title, its cards and how many it lost to fit.
fn block_view(
  page: Page,
  state: State,
  session: String,
  row: Row,
  block: rule.Block,
) -> Element(Message) {
  html.section([attribute.class("insights-group")], [
    html.h3([], [html.text(block.title)]),
    html.ul(
      [attribute.class("insights-cards")],
      list.map(block.cards, fn(one) {
        html.li([], [card_view(page, state, session, row, one)])
      }),
    ),
    case block.left {
      Some(left) ->
        html.p([attribute.class("insights-note")], [
          html.text(rule.left_words(left)),
        ])
      None -> element.none()
    },
  ])
}

/// The fold of cards from before the reader's mark. It is closed until pressed.
fn fold_view(
  page: Page,
  state: State,
  session: String,
  row: Row,
  before: List(Card),
) -> Element(Message) {
  // A row with nothing from before the mark has no fold.
  case before {
    [] -> element.none()
    _ -> {
      let open = set.contains(state.folds, session)

      html.section([attribute.class("insights-group")], [
        html.button(
          [
            attribute.class("insights-fold"),
            attribute.type_("button"),
            expanded(case open {
              True -> Chosen
              False -> Unchosen
            }),
            event.on_click(FoldToggled(session)),
          ],
          [html.text("Before you last caught up")],
        ),
        case open {
          True ->
            html.ul(
              [attribute.class("insights-cards")],
              list.map(before, fn(one) {
                html.li([], [card_view(page, state, session, row, one)])
              }),
            )
          False -> element.none()
        },
      ])
    }
  }
}

/// One card. Its head is the control that opens it. Opening shows its sources
/// and the marks.
fn card_view(
  page: Page,
  state: State,
  session: String,
  row: Row,
  one: Card,
) -> Element(Message) {
  let key = rule.CardKey(session, one.id)
  let open = mood(state.open_card, Some(key))

  html.article(
    [attribute.class("insights-card"), keys(key)],
    list.flatten([
      [card_head(state, row, key, one, open)],
      card_body(one),
      case open {
        Chosen -> open_view(page, state, key, one)
        Unchosen -> []
      },
    ]),
  )
}

/// The key handler of a card: U, N and W, from the key and the properties the
/// press needs to be told from typing.
fn keys(key: rule.CardKey) -> Attribute(Message) {
  event.on("keydown", {
    use pressed <- decode.field("key", decode.string)
    use ctrl <- decode.optional_field("ctrlKey", False, decode.bool)
    use meta <- decode.optional_field("metaKey", False, decode.bool)
    use alt <- decode.optional_field("altKey", False, decode.bool)
    use tag <- decode.optional_field(
      "target",
      "",
      decode.at(["tagName"], decode.string),
    )

    let press =
      Press(
        key: pressed,
        modifier: case ctrl || meta || alt {
          True -> Modified
          False -> NoModifier
        },
        target: case tag {
          "INPUT" | "TEXTAREA" | "SELECT" -> InText
          _ -> NotText
        },
      )

    // A key that marks nothing is dropped, so the event is not sent at all.
    case key_message(key, press) {
      Some(message) -> decode.success(message)
      None -> decode.failure(NowToggled, "a key that marks nothing")
    }
  })
  |> server_component.include(["ctrlKey", "metaKey", "altKey", "target.tagName"])
}

/// The card's head: its kind, whether it is new, its time and its mark.
fn card_head(
  state: State,
  row: Row,
  key: rule.CardKey,
  one: Card,
  open: Mood,
) -> Element(Message) {
  let mark = mark_of(state, key, one.mark)

  html.button(
    [
      attribute.class("insights-card-head"),
      attribute.type_("button"),
      expanded(open),
      event.on_click(CardToggled(key)),
    ],
    list.flatten([
      [
        html.span([attribute.class("insights-kind")], [
          html.text(kind_words(one.kind)),
        ]),
      ],
      case rule.shows_new(row, one.age) {
        True -> [
          html.span([attribute.class("insights-new")], [html.text("New")]),
        ]
        False -> []
      },
      case one.at {
        Some(at) -> [
          html.span([attribute.class("insights-time")], [
            html.text(rule.utc_words(at)),
          ]),
        ]
        None -> []
      },
      case mark {
        Some(mark) -> [
          html.span([attribute.class("insights-mark")], [
            html.text("Marked: " <> mark_words(mark)),
          ]),
        ]
        None -> []
      },
    ]),
  )
}

/// The kind word of a card.
fn kind_words(kind: insights_feed.Kind) -> String {
  case kind {
    insights_feed.Known(kind) -> card.kind_words(kind)
    insights_feed.Note -> "Note"
  }
}

/// The word of a line mark.
fn mark_words(mark: LineMark) -> String {
  case mark {
    insights_feed.Useful -> "Useful"
    insights_feed.Noise -> "Noise"
    insights_feed.Wrong -> "Wrong"
  }
}

/// The card's words, its quote and who wrote it. A card that may be waiting on
/// the reader draws only its quote, never the model's text.
fn card_body(one: Card) -> List(Element(Message)) {
  // A waiting card has no words of its own to draw, only its quote.
  let words = case rule.is_waiting(one) {
    True -> []
    False -> [
      html.p([attribute.class("insights-text")], [
        html.text(session_brief.untrusted_text(one.text)),
      ]),
    ]
  }

  // A line the model wrote from the brief says so, since it is a summary.
  let summary = case one.source {
    insights_feed.FromBrief -> [
      html.span([attribute.class("insights-summary")], [html.text("Summary")]),
    ]
    insights_feed.FromFact
    | insights_feed.FromClaim
    | insights_feed.FromAnswer
    | insights_feed.FromQuote
    | insights_feed.FromGap
    | insights_feed.FromHarness
    | insights_feed.NoSource -> []
  }

  list.flatten([
    summary,
    words,
    quote_view(one),
    clipped_note(one),
  ])
}

/// A card that was cut to fit says so.
fn clipped_note(one: Card) -> List(Element(Message)) {
  // An empty list of clipped texts means the card is whole.
  case one.clipped {
    [] -> []
    [_, ..] -> [
      html.p([attribute.class("insights-note")], [
        html.text("Some of this text was clipped."),
      ]),
    ]
  }
}

/// The quote of a fact, claim, answer or quote card, with who wrote it.
fn quote_view(one: Card) -> List(Element(Message)) {
  // Only a fact, a claim, an answer or a quote carries words of a person or a
  // record worth quoting.
  let quoted = case one.source {
    insights_feed.FromFact
    | insights_feed.FromClaim
    | insights_feed.FromAnswer
    | insights_feed.FromQuote -> True
    insights_feed.FromBrief
    | insights_feed.FromGap
    | insights_feed.FromHarness
    | insights_feed.NoSource -> False
  }

  // A quote is drawn only for such a card, and only when the card has one.
  case quoted, one.quote {
    True, Some(quote) -> [
      html.p([attribute.class("insights-quote")], [
        html.span([attribute.class("insights-who")], [
          html.text(author_words(one.by) <> " wrote: "),
        ]),
        html.text(session_brief.untrusted_text(quote)),
      ]),
    ]
    _, _ -> []
  }
}

/// Who wrote a quote. Only the reader is "You", and another person's name is
/// never drawn alone, so it can never read as the reader.
fn author_words(by: Option(insights_feed.Author)) -> String {
  case by {
    None -> "Someone"
    Some(author) ->
      case author.from, author.role, author.name {
        insights_feed.FromReader, _, _ -> "You"
        insights_feed.FromOther, insights_feed.PersonRole, Some(name) ->
          session_brief.untrusted_text(name) <> " (another person)"
        insights_feed.FromOther, role, _ -> role_words(role)
      }
  }
}

/// What wrote a record, for a role that is not a named person.
fn role_words(role: insights_feed.Role) -> String {
  case role {
    insights_feed.PersonRole -> "Another person"
    insights_feed.AgentRole -> "The agent"
    insights_feed.SubagentRole -> "A sub-agent"
    insights_feed.ToolRole -> "A tool"
    insights_feed.AttachmentRole -> "An attachment"
    insights_feed.HarnessRole -> "Loom"
    insights_feed.UnknownRole -> "Another source"
  }
}

/// What opening a card shows: its sources when there are any, and the marks.
fn open_view(
  page: Page,
  state: State,
  key: rule.CardKey,
  one: Card,
) -> List(Element(Message)) {
  list.append(sources_view(page, key, one), marks_view(state, key, one))
}

/// The cited records of a card. A card that cannot have sources draws none.
fn sources_view(
  page: Page,
  key: rule.CardKey,
  one: Card,
) -> List(Element(Message)) {
  case one.source {
    insights_feed.FromGap
    | insights_feed.FromHarness
    | insights_feed.NoSource -> []
    insights_feed.FromBrief
    | insights_feed.FromFact
    | insights_feed.FromClaim
    | insights_feed.FromAnswer
    | insights_feed.FromQuote ->
      case dict.get(page.sources, key) {
        Ok(sources) -> [
          html.ul(
            [attribute.class("insights-sources")],
            list.map(sources.records, record_view),
          ),
        ]
        Error(Nil) -> [
          html.p([attribute.class("insights-note")], [
            html.text("No sources are loaded."),
          ]),
        ]
      }
  }
}

/// One cited record, with who wrote it and when.
fn record_view(record: insights_feed.Record) -> Element(Message) {
  // A record names its writer when it has a name, and its role when it has not.
  let who = case record.name {
    Some(name) -> session_brief.untrusted_text(name)
    None -> role_words(record.by)
  }

  html.li([attribute.class("insights-record")], [
    html.span([attribute.class("insights-who")], [
      html.text(who <> ", " <> rule.utc_words(record.at)),
    ]),
    html.p([attribute.class("insights-text")], [
      html.text(session_brief.untrusted_text(record.text)),
    ]),
    case record.clipped {
      insights_feed.Clipped ->
        html.p([attribute.class("insights-note")], [
          html.text("This record was clipped."),
        ])
      insights_feed.Whole -> element.none()
    },
  ])
}

/// Useful, Noise and Wrong, on a card that is neither a gap nor a count.
fn marks_view(
  state: State,
  key: rule.CardKey,
  one: Card,
) -> List(Element(Message)) {
  // A gap and a count are drawn by Loom and not read by a person, so they take
  // no mark.
  case one.source, one.kind {
    insights_feed.FromGap, _
    | insights_feed.FromHarness, _
    | _, insights_feed.Known(card.CouldNotBeRead)
    | _, insights_feed.Known(card.Counted)
    -> []
    _, _ -> {
      let current = mark_of(state, key, one.mark)

      [
        html.div(
          [
            attribute.class("insights-marks"),
            attribute.attribute("role", "group"),
            attribute.attribute("aria-label", "Mark this card"),
          ],
          list.map(
            [insights_feed.Useful, insights_feed.Noise, insights_feed.Wrong],
            fn(mark) {
              html.button(
                [
                  attribute.class("insights-mark-button"),
                  attribute.type_("button"),
                  pressed(mood(current, Some(mark))),
                  event.on_click(CardMarked(key, mark)),
                ],
                [html.text(mark_words(mark))],
              )
            },
          ),
        ),
      ]
    }
  }
}

// --- the other sessions -----------------------------------------------------

/// The one row of sessions with no card, each with its reason. One opens in
/// place at a time.
fn others(plan: rule.Plan, state: State) -> Element(Message) {
  let drawn =
    list.filter(plan.others, fn(other) {
      shown(state.filter, other.known.session)
    })

  // With no other session in view, the row and its heading are not drawn.
  case drawn {
    [] -> element.none()
    _ ->
      html.section(
        [
          attribute.class("insights-others"),
          attribute.attribute("aria-label", "Other sessions"),
        ],
        [
          html.h2([], [html.text("Other sessions")]),
          html.ul(
            [attribute.class("insights-cards")],
            list.map(drawn, fn(other) { other_view(state, other) }),
          ),
        ],
      )
  }
}

/// One session of the row of others.
fn other_view(state: State, other: rule.Other) -> Element(Message) {
  let id = other.known.session
  let open = state.open_other == Some(id)

  html.li([attribute.class("insights-other")], [
    html.button(
      [
        attribute.class("insights-other-head"),
        attribute.type_("button"),
        expanded(case open {
          True -> Chosen
          False -> Unchosen
        }),
        event.on_click(OtherToggled(id)),
      ],
      [
        html.span([attribute.class("insights-other-name")], [
          html.text(session_brief.untrusted_text(other.known.name)),
        ]),
        html.span([attribute.class("insights-reason")], [
          html.text(rule.reason_words(other.reason)),
        ]),
      ],
    ),
    case open {
      True -> other_detail(other)
      False -> element.none()
    },
  ])
}

/// What an open session of the row says: its workspace, state and head.
fn other_detail(other: rule.Other) -> Element(Message) {
  html.div([attribute.class("insights-detail")], [
    html.p([attribute.class("insights-meta")], [
      html.text(
        session_brief.untrusted_text(other.known.workspace)
        <> " · "
        <> rule.run_words(other.needs.run),
      ),
    ]),
    head_line(other.head, rule.needs_words(other.needs)),
  ])
}

/// What an empty page says.
fn empty(plan: rule.Plan) -> Element(Message) {
  case plan.cards, plan.others {
    [], [] ->
      html.p([attribute.class("insights-note")], [
        html.text("There are no sessions to show."),
      ])
    _, _ -> element.none()
  }
}
