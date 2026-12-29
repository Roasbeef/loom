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
import session_view/project_reactions
import web_view/markdown_view
import web_view/view/form_fields
import web_view/view/mark
import web_view/view/reaction_bar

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
    /// What the emoji under each message are drawn from.
    reactions: reaction_bar.Offer(message),
    /// The board's tickets, which say what each thread's state is now.
    tickets: List(board.Ticket),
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
    talk.Post(seq:, text:, extent:, outcome:, ticket:, at_ms:, marks:, ..) ->
      post(
        offer,
        text,
        extent,
        outcome,
        ticket,
        at_ms,
        emoji(offer, seq, marks),
      )
    talk.Answer(seq:, text:, extent:, at_ms:, marks:, ..) ->
      answer(offer, text, extent, at_ms, emoji(offer, seq, marks))
    talk.Message(
      seq:,
      text:,
      extent:,
      want:,
      options:,
      recommended:,
      about:,
      at_ms:,
      marks:,
    ) ->
      message_card(
        offer,
        text,
        extent,
        want,
        choices(options, recommended),
        about,
        at_ms,
        emoji(offer, seq, marks),
      )
    talk.Ticket(seq:, ticket:, title:, change:, stage:, at_ms:) ->
      turn(offer, seq, ticket, title, change, stage, at_ms)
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
  reactions: Element(message),
) -> Element(message) {
  // The ticket's id means nothing to a reader, so the line names the thread by
  // its title and pressing it opens the one meant.
  let named =
    option.map(ticket, fn(id) {
      case found(offer, id) {
        Ok(held) -> "“" <> board.title_words(held) <> "”"
        Error(Nil) -> "this thread"
      }
    })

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
    html.div([attribute.class("pchat-under")], [
      fate,
      age(offer, at_ms),
      reactions,
    ]),
  ])
}

/// Whether the router would pick an answer itself.
type Standing {
  Recommended
  Offered
}

/// One answer a question suggests.
type Choice {
  Choice(words: String, standing: Standing)
}

/// The suggested answers, with the one the router would pick marked. The
/// daemon names it by its place in the list, counted from zero.
///
/// ## Examples
///
/// ```gleam
/// // choices(["yes", "no"], Some(1))
/// ```
fn choices(options: List(String), recommended: Option(Int)) -> List(Choice) {
  list.index_map(options, fn(words, at) {
    Choice(words, case recommended == Some(at) {
      True -> Recommended
      False -> Offered
    })
  })
}

/// The router's reply, as prose.
fn answer(
  offer: Offer(message),
  text: String,
  extent: talk.Extent,
  at_ms: Option(Int),
  reactions: Element(message),
) -> Element(message) {
  html.article([attribute.class("pchat-answer")], [
    prose(cut(text, extent)),
    html.div([attribute.class("pchat-under")], [age(offer, at_ms), reactions]),
  ])
}

/// A message the router wrote unasked. A question shows its suggested answers,
/// and pressing one sends its words as a request.
fn message_card(
  offer: Offer(message),
  text: String,
  extent: talk.Extent,
  want: talk.Want,
  options: List(Choice),
  about: Option(String),
  at_ms: Option(Int),
  reactions: Element(message),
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
              event.on_click(offer.request(each.words)),
            ],
            [
              html.text(each.words),
              case each.standing {
                Recommended ->
                  html.em([attribute.class("pchat-recommended")], [
                    html.text(" recommended"),
                  ])
                Offered -> element.none()
              },
            ],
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
      html.div([attribute.class("pchat-under")], [age(offer, at_ms), reactions]),
    ],
  )
}

/// The emoji on the message at line `seq`, which sit on its age line.
fn emoji(
  offer: Offer(message),
  seq: Int,
  marks: List(project_reactions.Mark),
) -> Element(message) {
  reaction_bar.view(offer.reactions, "line:" <> int.to_string(seq), marks)
}

/// The board's row for a ticket, when it still holds one.
fn found(offer: Offer(message), id: String) -> Result(board.Ticket, Nil) {
  list.find(offer.tickets, fn(each) { each.id == id })
}

/// What happened to a thread, at the place it happened. While the thread still
/// waits on the owner, its latest such line is a card holding what it asks;
/// every other line is history, quiet and in the past tense.
fn turn(
  offer: Offer(message),
  seq: Int,
  ticket: String,
  title: String,
  change: talk.Change,
  stage: board.Stage,
  at_ms: Option(Int),
) -> Element(message) {
  case change, waiting(offer, seq, ticket) {
    talk.NeedsPerson, Some(held) ->
      waiting_card(offer, ticket, title, held, at_ms)
    talk.NeedsPerson, None | talk.Ended, _ | talk.UnknownChange(_), _ ->
      past(offer, ticket, title, change, stage, at_ms)
  }
}

/// The board's ticket, when it waits on the owner now and this line is the
/// newest one saying so.
fn waiting(
  offer: Offer(message),
  seq: Int,
  ticket: String,
) -> Option(board.Ticket) {
  // Only the newest "needs you" line of a ticket can be the live one.
  let newest =
    option.map(offer.conversation, fn(held) { list.reverse(held.entries) })
    |> option.unwrap([])
    |> list.find_map(fn(each) {
      case each {
        talk.Ticket(seq:, ticket: id, change: talk.NeedsPerson, ..)
          if id == ticket
        -> Ok(seq)
        talk.Ticket(..) | talk.Post(..) | talk.Answer(..) | talk.Message(..) ->
          Error(Nil)
      }
    })

  // The board has the last word on whether it still waits.
  case newest == Ok(seq), found(offer, ticket) {
    True, Ok(held) ->
      case board.attention(held.stage) {
        board.NeedsPerson -> Some(held)
        board.NeedsNobody -> None
      }
    True, Error(Nil) | False, _ -> None
  }
}

/// A thread that waits: its mark and title over the question it asks, or over
/// what stopped it. The words are a worker's, so they are text nodes.
fn waiting_card(
  offer: Offer(message),
  ticket: String,
  title: String,
  held: board.Ticket,
  at_ms: Option(Int),
) -> Element(message) {
  // A reported failure has its own shape; a review is not a question.
  let shape = case held.stage {
    board.PersonFailed -> mark.Failed
    board.PersonReview -> mark.Review
    _ -> mark.Needs
  }

  // What it asks, or why it stopped.
  let says = case held.question, held.stage {
    Some(asked), _ -> asked.text
    None, board.PersonReview -> "Ready for your review"
    None, board.PersonCheck -> "The check failed"
    None, _ -> "Needs you: " <> board.stage_word(held.stage)
  }

  html.article([attribute.class("pchat-turn")], [
    html.button(
      [
        attribute.type_("button"),
        attribute.class("pchat-waiting"),
        event.on_click(offer.ticket(ticket)),
      ],
      [
        mark.view(shape),
        html.span([attribute.class("pchat-turn-title")], [html.text(title)]),
        age(offer, at_ms),
        html.span([attribute.class("pchat-waiting-says")], [html.text(says)]),
      ],
    ),
  ])
}

/// One past line: what happened, in the past tense.
fn past(
  offer: Offer(message),
  ticket: String,
  title: String,
  change: talk.Change,
  stage: board.Stage,
  at_ms: Option(Int),
) -> Element(message) {
  // A past need is said in the past tense; the rest already is.
  let happened = case change {
    talk.NeedsPerson -> "needed you: " <> board.stage_word(stage)
    talk.Ended | talk.UnknownChange(_) -> talk.change_words(change, stage)
  }

  html.article([attribute.class("pchat-turn")], [
    html.button(
      [
        attribute.type_("button"),
        attribute.class("pchat-turn-row"),
        event.on_click(offer.ticket(ticket)),
      ],
      [
        html.span([attribute.class("pchat-turn-title")], [html.text(title)]),
        html.span([attribute.class("pchat-turn-change")], [html.text(happened)]),
        age(offer, at_ms),
      ],
    ),
  ])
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
