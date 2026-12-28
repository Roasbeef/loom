//// The middle of a project's page: what the owner and the router have said,
//// with the tickets' turns between, and the box that writes to the router.
////
//// The entries are `session_view/project_conversation`'s, which the terminal
//// decodes too. The router has read what strangers wrote, so its words are
//// untrusted: they are drawn through `markdown_view.quoted`, which makes every
//// string a text node, and a title or a suggested option is a text node too.
////
//// The scroller is a column that runs from its end (`column-reverse` in the
//// stylesheet), so a conversation opens at its newest entry and stays there as
//// entries arrive, with no script in the browser.
////
//// ## Flow
////
//// `view` → `log` → `entry` → `post` / `answer` / `message_card` / `turn`

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import lustre/attribute
import lustre/element.{type Element}
import lustre/element/html
import lustre/element/keyed
import lustre/event
import session_view/project_board as board
import session_view/project_conversation as talk
import web_view/markdown_view
import web_view/view/form_fields

/// What the column is given to draw.
pub type Offer(message) {
  Offer(
    /// The conversation, or none before the first read answered.
    conversation: Option(talk.Conversation),
    /// The time of the last read, which ages count from.
    now: Int,
    /// How many requests the page has sent, which keys the box so a recorded
    /// request leaves it empty.
    sent: Int,
    /// Whether a request is with the daemon.
    sending: Sending,
    /// The most bytes a request may be.
    limit: Int,
    /// What the page last said about a request, drawn under the box.
    note: Element(message),
    /// What waits above the box: the router's state and the count of what waits
    /// on the owner.
    footer: List(Element(message)),
    /// The message a request sends, given its text.
    request: fn(String) -> message,
    /// The message a link to a ticket sends.
    ticket: fn(String) -> message,
    /// The message that asks for the page above what is shown.
    older: message,
    /// The documents the project's threads made, drawn as cards.
    documents: List(Document),
    /// The message a document card sends, given the file's name.
    open: fn(String) -> message,
    /// The message that hides the column while the viewer is open.
    dock: message,
  )
}

/// A file a thread made, as its card in the conversation says it.
pub type Document {
  Document(
    /// The file's name.
    name: String,
    /// The version number, which tells one card from another.
    version: Int,
    /// Who saved it, in words.
    author: String,
    /// When, in Unix milliseconds.
    saved_ms: Int,
  )
}

/// Whether the box is waiting on the daemon.
pub type Sending {
  /// The box can be used.
  Open

  /// A request is out.
  Out
}

/// The column: the conversation over the request box.
///
/// ## Examples
///
/// ```gleam
/// // project_chat.view(offer)
/// ```
pub fn view(offer: Offer(message)) -> Element(message) {
  html.section(
    [
      attribute.class("pchat"),
      attribute.aria_label("Conversation with the router"),
    ],
    [
      // Shown only while the column is docked beside the viewer.
      html.div([attribute.class("pchat-docked-head")], [
        html.h3([], [html.text("Project chat")]),
        html.button(
          [
            attribute.type_("button"),
            attribute.class("viewer-button"),
            attribute.aria_label("Hide chat"),
            event.on_click(offer.dock),
          ],
          [html.text("✕")],
        ),
      ]),
      html.div([attribute.class("pchat-scroll")], [log(offer)]),
      html.div([attribute.class("pchat-foot")], [
        html.div([attribute.class("pchat-column")], [
          element.fragment(offer.footer),
          composer(offer),
          offer.note,
        ]),
      ]),
    ],
  )
}

/// The entries, oldest first, under the way to older ones. A page with no
/// conversation yet says what the column is for.
fn log(offer: Offer(message)) -> Element(message) {
  case offer.conversation {
    None -> empty("Reading the conversation.")
    Some(held) ->
      case held.entries {
        [] ->
          empty(
            "Tell the router what you want done. It opens a thread for each piece of work and answers you here.",
          )
        entries ->
          html.div([attribute.class("pchat-column")], [
            case held.earlier {
              Some(_) ->
                html.button(
                  [
                    attribute.type_("button"),
                    attribute.class("pchat-older"),
                    event.on_click(offer.older),
                  ],
                  [html.text("Load earlier")],
                )
              None -> element.none()
            },
            keyed.div(
              [attribute.class("pchat-entries")],
              rows(offer, entries, held.earlier),
            ),
          ])
      }
  }
}

/// The entries with each document's card before the first entry that came after
/// it was saved. A document older than the earliest entry shown, when there are
/// entries above, belongs up there.
fn rows(
  offer: Offer(message),
  entries: List(talk.Entry),
  earlier: Option(Int),
) -> List(#(String, Element(message))) {
  // A card older than what is shown waits for the earlier page.
  let start = case earlier, entries {
    Some(_), [first, ..] -> option.unwrap(first.at_ms, 0)
    Some(_), [] | None, _ -> 0
  }

  let cards =
    offer.documents
    |> list.filter(fn(each) { each.saved_ms >= start })
    |> list.sort(fn(one, two) { int.compare(one.saved_ms, two.saved_ms) })

  let #(done, left) =
    list.fold(entries, #([], cards), fn(state, each) {
      let #(done, cards) = state
      let #(before, after) =
        list.split_while(cards, fn(card) {
          card.saved_ms < option.unwrap(each.at_ms, 0)
        })
      let done =
        list.fold(before, done, fn(done, card) {
          [document(offer, card), ..done]
        })

      #([#(int.to_string(each.seq), entry(offer, each)), ..done], after)
    })

  list.append(list.reverse(done), list.map(left, document(offer, _)))
}

/// The card a new document has in the conversation.
fn document(
  offer: Offer(message),
  card: Document,
) -> #(String, Element(message)) {
  #(
    "doc-" <> int.to_string(card.version),
    html.button(
      [
        attribute.type_("button"),
        attribute.class("pchat-doc"),
        event.on_click(offer.open(card.name)),
      ],
      [
        html.span([attribute.class("pchat-doc-title")], [html.text(card.name)]),
        html.span([attribute.class("pchat-doc-meta")], [
          html.text(
            board.age_words(Some(card.saved_ms), offer.now)
            <> " · "
            <> card.author,
          ),
        ]),
      ],
    ),
  )
}

/// The sentence a column with no entries shows.
fn empty(words: String) -> Element(message) {
  html.div([attribute.class("pchat-column")], [
    html.p([attribute.class("pchat-empty")], [html.text(words)]),
  ])
}

/// One entry, by what it is.
fn entry(offer: Offer(message), each: talk.Entry) -> Element(message) {
  case each {
    talk.Post(text:, extent:, outcome:, ticket:, at_ms:, ..) ->
      post(offer, text, extent, outcome, ticket, at_ms)
    talk.Answer(text:, extent:, at_ms:, ..) ->
      answer(offer, text, extent, at_ms)
    talk.Message(text:, extent:, want:, options:, about:, at_ms:, ..) ->
      message_card(offer, text, extent, want, options, about, at_ms)
    talk.Ticket(ticket:, title:, change:, stage:, at_ms:, ..) ->
      turn(offer, ticket, title, change, stage, at_ms)
  }
}

/// The owner's message, at the right, with what became of it.
fn post(
  offer: Offer(message),
  text: String,
  extent: talk.Extent,
  outcome: talk.Outcome,
  ticket: Option(String),
  at_ms: Option(Int),
) -> Element(message) {
  // The ticket's id means nothing to a reader, so the line says "this
  // thread" and pressing it opens the one meant.
  let named = option.map(ticket, fn(_) { "this thread" })

  // An answered post has its answer below it, so it says nothing more.
  let fate = case talk.outcome_words(outcome, named), ticket {
    Some(words), Some(id) ->
      html.button(
        [
          attribute.type_("button"),
          attribute.class("pchat-fate pchat-link"),
          event.on_click(offer.ticket(id)),
        ],
        [html.text(words)],
      )
    Some(words), None ->
      html.p([attribute.class("pchat-fate")], [html.text(words)])
    None, _ -> element.none()
  }

  html.article([attribute.class("pchat-post")], [
    html.div([attribute.class("pchat-bubble")], [
      html.text(cut(text, extent)),
    ]),
    html.div([attribute.class("pchat-under")], [fate, age(offer, at_ms)]),
  ])
}

/// The router's reply, as prose.
fn answer(
  offer: Offer(message),
  text: String,
  extent: talk.Extent,
  at_ms: Option(Int),
) -> Element(message) {
  html.article([attribute.class("pchat-answer")], [
    prose(cut(text, extent)),
    html.div([attribute.class("pchat-under")], [age(offer, at_ms)]),
  ])
}

/// A message the router wrote unasked. A question shows its suggested answers,
/// and pressing one sends its words as a request.
fn message_card(
  offer: Offer(message),
  text: String,
  extent: talk.Extent,
  want: talk.Want,
  options: List(String),
  about: Option(String),
  at_ms: Option(Int),
) -> Element(message) {
  // Only a message that asks for an answer offers the choices.
  let answerable = case want {
    talk.AnAnswer ->
      html.div(
        [attribute.class("pchat-options")],
        list.map(options, fn(each) {
          html.button(
            [
              attribute.type_("button"),
              attribute.class("pchat-option"),
              attribute.disabled(offer.sending == Out),
              event.on_click(offer.request(each)),
            ],
            [html.text(each)],
          )
        }),
      )
    talk.NoLonger ->
      html.p([attribute.class("pchat-fate")], [html.text("Answered")])
    talk.Nothing -> element.none()
  }

  html.article(
    [
      attribute.class("pchat-card"),
      case want {
        talk.AnAnswer -> attribute.class("pchat-card-asking")
        talk.NoLonger | talk.Nothing -> attribute.none()
      },
    ],
    [
      html.p([attribute.class("pchat-card-head")], [
        html.text(case want {
          talk.AnAnswer -> "The router asks"
          talk.NoLonger | talk.Nothing -> "From the router"
        }),
        case about {
          Some(title) -> html.span([], [html.text(" · " <> title)])
          None -> element.none()
        },
      ]),
      prose(cut(text, extent)),
      answerable,
      html.div([attribute.class("pchat-under")], [age(offer, at_ms)]),
    ],
  )
}

/// A ticket that came to need a person, or ended: one line that opens it.
fn turn(
  offer: Offer(message),
  ticket: String,
  title: String,
  change: talk.Change,
  stage: board.Stage,
  at_ms: Option(Int),
) -> Element(message) {
  html.article([attribute.class("pchat-turn")], [
    html.button(
      [
        attribute.type_("button"),
        attribute.class("pchat-turn-row"),
        event.on_click(offer.ticket(ticket)),
      ],
      [
        html.span([attribute.class(dot_class(change))], []),
        html.span([attribute.class("pchat-turn-title")], [html.text(title)]),
        html.span([attribute.class("pchat-turn-change")], [
          html.text(talk.change_words(change, stage)),
        ]),
        age(offer, at_ms),
      ],
    ),
  ])
}

/// The mark of a turn: waiting on the owner, or done.
fn dot_class(change: talk.Change) -> String {
  case change {
    talk.NeedsPerson -> "thread-dot thread-dot-you"
    talk.Ended | talk.UnknownChange(_) -> "thread-dot thread-dot-done"
  }
}

/// Untrusted words, as Markdown with every string a text node.
fn prose(text: String) -> Element(message) {
  html.div(
    [attribute.class("pchat-prose"), attribute.class("markdown")],
    markdown_view.quoted(text),
  )
}

/// A text the daemon cut ends in an ellipsis.
fn cut(text: String, extent: talk.Extent) -> String {
  case extent {
    talk.Whole -> text
    talk.Cut -> text <> "…"
  }
}

/// How long ago an entry was, when the daemon said.
fn age(offer: Offer(message), at_ms: Option(Int)) -> Element(message) {
  case at_ms {
    Some(_) ->
      html.span([attribute.class("pchat-age")], [
        html.text(board.age_words(at_ms, offer.now)),
      ])
    None -> element.none()
  }
}

/// The box. It is keyed by how many requests the page has sent, so a recorded
/// request leaves it empty.
fn composer(offer: Offer(message)) -> Element(message) {
  keyed.div([attribute.class("pchat-compose")], [
    #(
      "request-" <> int.to_string(offer.sent),
      html.form(
        [
          attribute.class("pchat-form"),
          event.on("submit", form_fields.one("request", offer.request))
            |> event.prevent_default,
        ],
        [
          html.textarea(
            [
              attribute.name("request"),
              attribute.class("pchat-box"),
              attribute.aria_label("Request"),
              attribute.placeholder("Ask the project for work"),
              attribute.attribute("rows", "2"),
              attribute.attribute("maxlength", int.to_string(offer.limit)),
            ],
            "",
          ),
          html.button(
            [
              attribute.type_("submit"),
              attribute.class("pchat-send"),
              attribute.disabled(offer.sending == Out),
              attribute.aria_label("Send to the router"),
            ],
            [
              html.text(case offer.sending {
                Out -> "…"
                Open -> "↑"
              }),
            ],
          ),
        ],
      ),
    ),
  ])
}
