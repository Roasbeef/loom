//// The inbox's thread for a project ticket that waits on a person, and the
//// pane that reads it (protocol-change/051, the addendum on project tickets on
//// Home; `docs/design-notes/attention-inbox/README.md`, phase 2).
////
//// This is the one view of a project ticket: the inbox's reading pane and the
//// project page's right-hand pane both call `pane`, so a ticket has the same
//// controls, check output and thread wherever it is opened.
////
//// A row is `view/inbox_parts`' two-line row: a dot, the stage as words and how
//// long ago the ticket opened, then a chip and the ticket's head. The pane's
//// eyebrow says the stage in words, its title is the ticket's head and, when a
//// worker session is bound, the worker's name (`ticket_rule.headline`: a failed
//// check is titled by its failure), and its meta line states the worker
//// session's state, the failure's classification, when the ticket opened and why
//// it was allowed (`ticket_rule.state_words`). The body then draws the check's
//// output, the worker's session as a button, the messages the worker was given,
//// the worker's question, and "Your move" with the controls the daemon lists. A
//// ticket with an open question has its answer box in the pane's message block,
//// headed "Or message" and the worker's name, with Send in the outbox bar at the
//// pane's foot. The board carries no branch and no diff stat, so none is drawn.
////
//// Everything a ticket holds, its title, its stage word, its question and
//// options, its pull request and the daemon's reason for a failure, is drawn
//// as a text node and nowhere else. No attribute, class or key carries it. The
//// handlers carry the ticket's address, which the server drew into them, and
//// the answer form carries the question's sequence number, which the page drew
//// and the daemon checks again. The classes are complete literals.
////
//// The controls are the ones `web_view/ticket_rule.controls` leaves, so this
//// module decides none. Close, Stop and Publish first turn into a question
//// that names the act, with a button that confirms it and one that keeps the
//// ticket. A page that may not operate is handed no controls and draws the
//// words that say who can act.
////
//// ## Flow
////
//// `row` → `pane` → `checked` → `question` → `move` → `answer_block`
////
//// 1. `row` draws one thread in the list.
//// 2. `pane` draws the ticket's stage, title, facts and notice.
//// 3. `checked` draws the check's sentence and output.
//// 4. `question` draws what the worker asked.
//// 5. `move` draws "Your move": a button for each act the daemon lists, or
////    the confirmation for one that was pressed.
//// 6. `answer_block` draws the answer box when the daemon lists an answer.

import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set.{type Set}
import gleam/string
import lustre/attribute
import lustre/element.{type Element}
import lustre/element/html
import lustre/element/keyed
import lustre/event
import session_view/project_board as board
import web_view/ticket_rule.{type Control, type Key, type Opened, type Waiting}
import web_view/view/inbox_parts as parts

/// The most characters of an answer the box takes.
pub const answer_limit = 8192

/// What the pane draws from, and the messages its buttons send.
pub type Offer(message) {
  Offer(
    /// The time the board was read, which the ticket's age counts from.
    now: Int,
    /// The open thread: its address, its last read, its notice and what it is
    /// asking about.
    opened: Opened,
    /// The ticket the thread draws, from its last read or the board's row.
    ticket: board.Ticket,
    /// What the page may do to a ticket.
    standing: ticket_rule.Standing,
    /// The controls the daemon's list and the page's standing leave.
    controls: List(Control),
    /// What a press on a control sends. The control was drawn into the handler.
    press: fn(Control) -> message,
    /// What the answer form's submit sends: the question's sequence number it
    /// was drawn with, and the text.
    answer: fn(Int, String) -> message,
    /// What the confirmation's button sends, given the ticket's address and the
    /// act it asks about. Both are drawn into the handler.
    confirm: fn(Key, Control) -> message,
    /// What the confirmation's "Keep" sends.
    keep: message,
    /// What the pane's back control sends on a narrow screen: show the list.
    back: message,
    /// The worker session's name, when the page lists the session. The title
    /// and the message box name it; a ticket with none says "the worker".
    worker: Option(String),
    /// How the pane is shown on a narrow screen: over the list when a press chose
    /// it, behind the list when the page showed it unasked.
    opening: parts.Opening,
    /// The words of the back control, which name the list it returns to.
    back_words: String,
    /// What opens the worker's session, when the ticket has one and the page may
    /// ask for it. A ticket whose session the page cannot open draws words and
    /// no button.
    open_worker: Option(message),
  )
}

/// One ticket's row: a button that opens its thread. The name is the stage in
/// words, the chip says "Ticket" and the head is the ticket's head and its
/// worker, the same words as the pane's title. The age is how long ago the
/// opening message arrived, and none when the board did not say.
///
/// ## Examples
///
/// ```gleam
/// // ticket_thread.row(waiting, now, None, set.new(), None, Picked)
/// ```
pub fn row(
  waiting: Waiting,
  now: Int,
  selected: Option(Key),
  opened: Set(String),
  worker: Option(String),
  pick: fn(Key) -> message,
) -> Element(message) {
  let ticket = waiting.ticket

  parts.row(
    parts.Facts(
      reading: parts.reading(opened, ticket_rule.opened_key(waiting.key)),
      name: board.stage_word(ticket.stage),
      age: option.map(ticket.opened_ms, fn(_) {
        parts.Age(board.age_words(ticket.opened_ms, now), parts.Ordinary)
      }),
      kind: "Ticket",
      head: parts.words(titled(ticket, worker)),
      selection: case selected == Some(waiting.key) {
        True -> parts.Selected
        False -> parts.Unselected
      },
    ),
    pick(waiting.key),
  )
}

/// The pane of the open ticket thread.
///
/// ## Examples
///
/// ```gleam
/// // ticket_thread.pane(offer)
/// ```
pub fn pane(offer: Offer(message)) -> Element(message) {
  let ticket = offer.ticket

  parts.pane_named(
    offer.back_words,
    offer.opening,
    offer.back,
    [
      parts.eyebrow("Ticket", board.stage_word(ticket.stage), None),
      parts.title(titled(ticket, offer.worker)),
      html.p([attribute.class("inbox-meta")], [
        html.text(
          ticket_rule.state_words(offer.opened.detail, ticket)
          <> " "
          <> string.capitalise(board.opened_words(ticket.opened_ms, offer.now))
          <> ". "
          <> board.mandate_words(ticket.mandate),
        ),
      ]),
      failure(ticket),
      runs_on(ticket),
      pull_request(ticket),
      landed(ticket),
      checked(ticket, offer.now),
      worker_session(offer),
      thread(offer.opened.detail),
      question(offer),
      move(offer),
    ],
    answer_block(offer),
    outbox(offer),
  )
}

/// The ticket's head and, when a worker session is bound and named, the worker:
/// `<head> · <worker>`. A failed check's head is its failure.
fn titled(ticket: board.Ticket, worker: Option(String)) -> String {
  case worker {
    Some(name) -> ticket_rule.headline(ticket) <> " · " <> name
    None -> ticket_rule.headline(ticket)
  }
}

/// What to call the worker in a heading that addresses it.
fn worker_name(offer: Offer(message)) -> String {
  option.unwrap(offer.worker, "the worker")
}

/// What the check made of the latest commit, as a sentence and, when the daemon
/// recorded it, the check's output under its own label.
///
/// The output is what a process printed while running the worker's code, so it
/// is one text node inside a `pre` and nowhere else: it can hold markup, and
/// the text node escapes it. The `pre` is `inbox-out`, which wraps long lines
/// and scrolls a long log inside a box of its own. A ticket whose check has made
/// nothing draws no section.
fn checked(ticket: board.Ticket, now: Int) -> Element(message) {
  case ticket.check {
    None -> element.none()
    Some(found) ->
      parts.section("Check", [
        html.p([attribute.class("inbox-meta")], [
          html.text(board.check_words(found, now)),
        ]),
        case found.output {
          Some(printed) ->
            html.pre([attribute.class("inbox-out")], [html.text(printed)])
          None -> element.none()
        },
      ])
  }
}

/// The worker's session: a button when the page may open it, and words when it
/// may not, so no button could only be refused.
fn worker_session(offer: Offer(message)) -> Element(message) {
  case offer.ticket.session, offer.open_worker {
    Some(_), Some(press) ->
      html.div([attribute.class("inbox-acts")], [
        html.button(
          [
            attribute.type_("button"),
            attribute.class("inbox-btn"),
            event.on_click(press),
          ],
          [html.text("Open the worker's session")],
        ),
      ])
    Some(_), None ->
      html.p([attribute.class("inbox-meta")], [
        html.text("The worker's session is not one this page can open."),
      ])
    None, _ ->
      html.p([attribute.class("inbox-meta")], [
        html.text("No worker session is bound yet."),
      ])
  }
}

/// The messages the worker was given, oldest first, when the read of the ticket
/// holds any. A message whose text the ledger does not hold says so, because an
/// empty line would read as an empty message. Every word is a text node.
fn thread(detail: Option(board.Detail)) -> Element(message) {
  case option.map(detail, fn(read) { read.inputs }) {
    None | Some([]) -> element.none()
    Some(found) ->
      parts.section("Messages", [
        html.ul(
          [attribute.class("inbox-thread")],
          list.map(found, fn(each) {
            html.li([], [
              html.p([attribute.class("inbox-meta")], [
                html.text(
                  option.unwrap(each.actor, "someone")
                  <> " via "
                  <> option.unwrap(each.source, "a source")
                  <> " · "
                  <> board.delivery_words(each.delivery),
                ),
              ]),
              html.p([], [
                html.text(case each.text {
                  Some(text) -> text
                  None -> "(the text is not in the ledger)"
                }),
              ]),
            ])
          }),
        ),
      ])
  }
}

/// The bar at the pane's foot: the answer's Send when the page holds an Answer
/// control for the open question, and what the page last said about an act.
fn outbox(offer: Offer(message)) -> Element(message) {
  let sending = offer.opened.progress == ticket_rule.Sending

  // The answer's Send is drawn only for a question the daemon lists an Answer
  // control for.
  let answering = case offer.ticket.question {
    Some(asked) -> list.contains(offer.controls, ticket_rule.Answer(asked.seq))
    None -> False
  }

  // With nothing to answer the bar shows only what the page said about an act.
  case answering, offer.opened.notice {
    False, None -> element.none()
    False, Some(_) ->
      parts.outbox_bar(
        "",
        notice_words(offer.opened.notice),
        [],
        element.none(),
      )
    True, _ ->
      parts.outbox_bar(
        "Not sent.",
        case notice_words(offer.opened.notice) {
          "" -> "Nothing is sent until you press Send answer."
          words -> words
        },
        [],
        html.button(
          [
            attribute.type_("submit"),
            attribute.attribute("form", answer_form_id),
            attribute.class("inbox-primary"),
            attribute.disabled(sending),
          ],
          [
            html.text(case offer.opened.progress {
              ticket_rule.Sending -> "Sending"
              ticket_rule.Resting -> "Send answer"
            }),
          ],
        ),
      )
  }
}

/// The words of the page's last statement about an act, or none.
fn notice_words(notice: Option(ticket_rule.Notice)) -> String {
  case notice {
    None -> ""
    Some(ticket_rule.Told(words)) -> words
    Some(ticket_rule.Refused(words)) -> words
  }
}

/// The id of the answer form, which the bar's Send names in its `form`
/// attribute. Only one ticket's thread is open at a time.
const answer_form_id = "inbox-answer-form"

/// The daemon's reason for a worker that never reported, when it gave one.
fn failure(ticket: board.Ticket) -> Element(message) {
  case ticket.failure {
    Some(why) ->
      html.p([attribute.class("inbox-meta")], [
        html.text("The worker failed: " <> why),
      ])
    None -> element.none()
  }
}

/// The machine the worker runs on, when it is not the daemon's own.
fn runs_on(ticket: board.Ticket) -> Element(message) {
  case ticket.runs_on {
    Some(place) ->
      html.p([attribute.class("inbox-meta")], [
        html.text(board.runs_on_words(place)),
      ])
    None -> element.none()
  }
}

/// The ticket's pull request address as text, once there is one. It is not a
/// link: the address is text a worker reported.
fn pull_request(ticket: board.Ticket) -> Element(message) {
  case ticket.pull_request {
    Some(address) ->
      html.p([attribute.class("inbox-meta")], [
        html.text("Pull request: " <> address),
      ])
    None -> element.none()
  }
}

/// The branch of the owner's repository the work was last put on, once it was.
fn landed(ticket: board.Ticket) -> Element(message) {
  case ticket.landed {
    Some(found) ->
      html.p([attribute.class("inbox-meta")], [
        html.text(board.landed_words(found)),
      ])
    None -> element.none()
  }
}

/// The worker's question with its options, and the answer form when the page
/// holds an Answer control for it. A ticket with no open question says so.
fn question(offer: Offer(message)) -> Element(message) {
  case offer.ticket.question {
    None ->
      html.p([attribute.class("inbox-meta")], [html.text("No open question.")])
    Some(asked) ->
      parts.section("The worker's question", [
        parts.quote_whole("The worker asks, untrusted text", asked.text),
        case asked.options {
          [] -> element.none()
          found ->
            html.p([attribute.class("inbox-meta")], [
              html.text("Options: " <> string.join(found, " · ")),
            ])
        },
      ])
  }
}

/// The message block: the answer box under "Or message" and the worker's name,
/// or nothing when the page holds no Answer control for the open question. The
/// box is keyed by how many answers were recorded, so a recorded answer leaves
/// an empty box and a refused one keeps the text.
fn answer_block(offer: Offer(message)) -> List(Element(message)) {
  case offer.ticket.question {
    Some(asked) ->
      case list.contains(offer.controls, ticket_rule.Answer(asked.seq)) {
        True -> [
          parts.section("Or message " <> worker_name(offer), [
            answer_form(offer, asked.seq),
          ]),
        ]
        False -> []
      }
    None -> []
  }
}

/// The answer form, drawn under the message block's heading.
fn answer_form(offer: Offer(message), seq: Int) -> Element(message) {
  keyed.div([attribute.class("inbox-send")], [
    #(
      "ticket-answer-"
        <> offer.opened.key.project
        <> "-"
        <> offer.opened.key.ticket
        <> "-"
        <> int.to_string(seq)
        <> "-"
        <> int.to_string(offer.opened.answered),
      html.form(
        [
          attribute.id(answer_form_id),
          attribute.class("inbox-form"),
          event.on("submit", submitted(seq, offer.answer))
            |> event.prevent_default,
        ],
        [
          html.textarea(
            [
              attribute.name("answer"),
              attribute.class("inbox-ta"),
              attribute.aria_label("Answer"),
              attribute.placeholder("Answer the worker"),
              attribute.attribute("rows", "3"),
              attribute.attribute("maxlength", int.to_string(answer_limit)),
            ],
            "",
          ),
        ],
      ),
    ),
  ])
}

/// The form's submit as the message that carries its one text field. Any other
/// field, a repeated one or a missing one refuses the event.
fn submitted(
  seq: Int,
  answer: fn(Int, String) -> message,
) -> decode.Decoder(message) {
  use fields <- decode.subfield(
    ["detail", "formData"],
    decode.list(form_field()),
  )

  // The form has exactly one field, so anything else is a forged event.
  case fields {
    [#("answer", text)] -> decode.success(answer(seq, text))
    _ -> decode.failure(answer(seq, ""), "ticket answer form")
  }
}

/// One field of a submitted form: its name and its value.
fn form_field() -> decode.Decoder(#(String, String)) {
  use name <- decode.field(0, decode.string)
  use value <- decode.field(1, decode.string)
  decode.success(#(name, value))
}

/// The buttons for Close, Retry, Recheck, Publish, Land and Stop, in the rule's
/// order, or the confirmation when one of the acts that cannot be undone was
/// pressed. A page that holds no control says who can act.
fn move(offer: Offer(message)) -> Element(message) {
  let buttons =
    list.filter(offer.controls, fn(control) {
      case control {
        ticket_rule.Answer(_) -> False
        ticket_rule.Close
        | ticket_rule.Retry
        | ticket_rule.Recheck
        | ticket_rule.Publish
        | ticket_rule.Land
        | ticket_rule.Stop -> True
      }
    })

  // Whether the daemon lists an answer for the open question decides whether
  // "Your move" is drawn over the answer box even when no button is left.
  let answering = case offer.ticket.question {
    Some(asked) -> list.contains(offer.controls, ticket_rule.Answer(asked.seq))
    None -> False
  }

  // A page that may not operate draws words and no button. One that may draws
  // the confirmation when an act was asked about, and otherwise one button for
  // each control left, under the "Your move" heading.
  case offer.standing, offer.opened.confirm, buttons {
    ticket_rule.Watching, _, _ ->
      html.p([attribute.class("inbox-meta")], [
        html.text("Only the owner's operating page can act on a ticket."),
      ])
    ticket_rule.Operating, ticket_rule.Asked(control), _ ->
      parts.section("Your move", [
        case list.contains(offer.controls, control) {
          True -> confirmation(offer, control)
          False -> buttons_row(offer, buttons)
        },
      ])
    ticket_rule.Operating, ticket_rule.Unasked, [] ->
      case answering {
        True -> parts.section("Your move", [])
        False -> element.none()
      }
    ticket_rule.Operating, ticket_rule.Unasked, [_, ..] ->
      parts.section("Your move", [buttons_row(offer, buttons)])
  }
}

/// A button for each control left, or nothing when none is. A failed check's
/// Retry is drawn as the recommended "Send back": it sends the failure back to a
/// worker, which is what the daemon's retry does.
fn buttons_row(
  offer: Offer(message),
  buttons: List(Control),
) -> Element(message) {
  case buttons {
    [] -> element.none()
    [_, ..] ->
      html.div(
        [attribute.class("inbox-acts")],
        list.map(buttons, fn(control) {
          // Only the retry of a failed check is recommended; every other
          // control is a plain button.
          let recommended = case control, offer.ticket.stage {
            ticket_rule.Retry, board.PersonCheck -> True
            ticket_rule.Retry, _
            | ticket_rule.Recheck, _
            | ticket_rule.Publish, _
            | ticket_rule.Land, _
            | ticket_rule.Close, _
            | ticket_rule.Stop, _
            | ticket_rule.Answer(_), _
            -> False
          }

          html.button(
            [
              attribute.type_("button"),
              attribute.class(case recommended {
                True -> "inbox-primary"
                False -> "inbox-btn"
              }),
              attribute.disabled(offer.opened.progress == ticket_rule.Sending),
              event.on_click(offer.press(control)),
            ],
            [
              html.text(case recommended {
                True -> "Send back"
                False -> ticket_rule.control_words(control)
              }),
            ],
          )
        }),
      )
  }
}

/// The question that guards Stop, Close or Publish: it names the act, says that
/// it cannot be undone, and offers a button that does it and one that does not.
fn confirmation(offer: Offer(message), control: Control) -> Element(message) {
  html.div([attribute.class("inbox-section")], [
    html.p([attribute.class("inbox-meta"), attribute.role("alert")], [
      html.text(ticket_rule.confirm_words(control)),
    ]),
    html.div([attribute.class("inbox-acts")], [
      html.button(
        [
          attribute.type_("button"),
          attribute.class("inbox-btn"),
          attribute.disabled(offer.opened.progress == ticket_rule.Sending),
          event.on_click(offer.confirm(offer.opened.key, control)),
        ],
        [html.text("Confirm: " <> ticket_rule.control_words(control))],
      ),
      html.button(
        [
          attribute.type_("button"),
          attribute.class("inbox-btn"),
          event.on_click(offer.keep),
        ],
        [html.text("Keep")],
      ),
    ]),
  ])
}
