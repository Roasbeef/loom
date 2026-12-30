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
//// title is the ticket's head and, when a worker session is bound, the worker's
//// name (`ticket_rule.headline`: a failed check is titled by its failure), with
//// one line under it saying whose move it is. The worker's question comes next,
//// as a card holding the answer box and its Send, so a phone shows both without
//// scrolling. Then what describes the work: the failure, the pull request, the
//// check's output, "Your move" with the acts that carry it on, the worker's
//// session, the messages it was given, and a folded "Details" line for the
//// policy and each message's route. Close and Stop are quiet buttons at the
//// end. The board carries no branch and no diff stat, so none is drawn.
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
//// `row` → `pane` → `question` → `checked` → `move` → `ending`
////
//// 1. `row` draws one thread in the list.
//// 2. `pane` draws the ticket's title, standing and body in order.
//// 3. `question` draws what the worker asked, and the answer box.
//// 4. `checked` draws the check's sentence and output.
//// 5. `move` draws "Your move": a button for each act that carries the work on,
////    or the confirmation for one that was pressed.
//// 6. `ending` draws Close and Stop, or their confirmation.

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
import web_view/project_cards
import web_view/ticket_rule.{type Control, type Key, type Opened, type Waiting}
import web_view/view/inbox_parts as parts
import web_view/view/mark
import web_view/view/reaction_bar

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
    /// What the emoji under each message of the thread are drawn from.
    reactions: reaction_bar.Offer(message),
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

/// The pane of the open ticket thread. The question comes first, with its
/// answer box directly under it, so a phone shows both without scrolling. What
/// describes the ticket follows, and the two acts that end it come last.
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
      parts.title(titled(ticket, offer.worker)),
      state_line(offer),
      question(offer),
      told(offer),
      failure(ticket),
      pull_request(ticket),
      landed(ticket),
      checked(ticket, offer.now),
      move(offer),
      html.p([attribute.class("inbox-meta")], [
        html.text(ticket_rule.state_words(offer.opened.detail, ticket)),
      ]),
      worker_session(offer),
      thread(offer),
      details(offer),
      ending(offer),
    ],
    [],
    element.none(),
  )
}

/// Where the ticket stands, on one quiet line: a state mark, whose move it is,
/// the stage in words and how long ago the ticket opened.
fn state_line(offer: Offer(message)) -> Element(message) {
  let stage = offer.ticket.stage

  // A review stage also needs a person, so it is asked about first.
  let #(shape, move) = case
    project_cards.is_review(stage),
    board.attention(stage),
    stage
  {
    True, _, _ -> #(mark.Review, "Ready for your review")
    False, board.NeedsPerson, _ -> #(mark.Needs, "Waiting on you")
    False, board.NeedsNobody, board.Working -> #(mark.Working, "In progress")
    False, board.NeedsNobody, board.Ended(_) -> #(mark.Ended, "Finished")
    False, board.NeedsNobody, _ -> #(mark.Quiet, "Not started")
  }

  // A stage whose word only repeats whose move it is goes unsaid.
  let named = case stage {
    board.PersonAnswer | board.PersonReview | board.Working -> []
    _ -> [
      html.span([], [html.text(board.stage_word(stage))]),
      html.text(" · "),
    ]
  }

  html.p(
    [attribute.class("ticket-state")],
    list.flatten([
      [mark.view(shape), html.text(move <> " · ")],
      named,
      [
        html.text(board.opened_words(offer.ticket.opened_ms, offer.now)),
      ],
    ]),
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
            attribute.class("inbox-btn ticket-quiet"),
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
fn thread(offer: Offer(message)) -> Element(message) {
  case option.map(offer.opened.detail, fn(read) { read.inputs }) {
    None | Some([]) -> element.none()
    Some(found) ->
      parts.section("Messages", [
        html.ul(
          [attribute.class("inbox-thread")],
          list.map(found, fn(each) {
            html.li([], [
              html.p([attribute.class("inbox-meta")], [
                html.text(option.unwrap(each.actor, "someone")),
              ]),
              html.p([], [
                html.text(case each.text {
                  Some(text) -> text
                  None -> "(the text is not in the ledger)"
                }),
              ]),
              reactions(offer, each),
            ])
          }),
        ),
      ])
  }
}

/// What the page last said about an act, where the person is looking when they
/// act: under the question's card.
fn told(offer: Offer(message)) -> Element(message) {
  case notice_words(offer.opened.notice) {
    "" -> element.none()
    words ->
      html.p([attribute.class("ticket-told"), attribute.role("status")], [
        html.text(words),
      ])
  }
}

/// The policy that allowed the ticket, where its worker runs and how each
/// message reached it: true, rarely wanted, and so folded away.
fn details(offer: Offer(message)) -> Element(message) {
  let ticket = offer.ticket

  // Each message's route, in the words the ledger recorded.
  let routes = case offer.opened.detail {
    Some(read) ->
      list.map(read.inputs, fn(each) {
        html.p([attribute.class("inbox-meta")], [
          html.text(
            option.unwrap(each.actor, "someone")
            <> " via "
            <> option.unwrap(each.source, "a source")
            <> " · "
            <> board.delivery_words(each.delivery),
          ),
        ])
      })
    None -> []
  }

  html.details([attribute.class("ticket-details")], [
    html.summary([], [html.text("Details")]),
    html.p([attribute.class("inbox-meta")], [
      html.text(board.mandate_words(ticket.mandate)),
    ]),
    runs_on(ticket),
    ..routes
  ])
}

/// The emoji on one message the worker was given. A message with no
/// conversation line has nothing a reaction could name.
fn reactions(offer: Offer(message), each: board.Input) -> Element(message) {
  case each.line {
    Some(line) ->
      reaction_bar.view(
        offer.reactions,
        "line:" <> int.to_string(line),
        each.marks,
      )
    None -> element.none()
  }
}

/// What the page last said about an act about an act, or none.
fn notice_words(notice: Option(ticket_rule.Notice)) -> String {
  case notice {
    None -> ""
    Some(ticket_rule.Told(words)) -> words
    Some(ticket_rule.Refused(words)) -> words
  }
}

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

/// The worker's question as a card: who wrote it, the question whole, its
/// options, and the answer box with its Send when the page holds an Answer
/// control for it. The words are a model's, which the card's caption says. A
/// ticket with no open question draws no card.
fn question(offer: Offer(message)) -> Element(message) {
  case offer.ticket.question {
    None -> element.none()
    Some(asked) ->
      html.section([attribute.class("ticket-question")], [
        parts.quote_whole("From the worker, written by a model", asked.text),
        case asked.options {
          [] -> element.none()
          found ->
            html.p([attribute.class("inbox-meta")], [
              html.text("Options: " <> string.join(found, " · ")),
            ])
        },
        case list.contains(offer.controls, ticket_rule.Answer(asked.seq)) {
          True -> answer_form(offer, asked.seq)
          False -> element.none()
        },
      ])
  }
}

/// The answer form and its Send. The box is keyed by how many answers were
/// recorded, so a recorded answer leaves an empty box and a refused one keeps
/// the text.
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
          html.button(
            [
              attribute.type_("submit"),
              attribute.class("inbox-primary"),
              attribute.disabled(offer.opened.progress == ticket_rule.Sending),
            ],
            [
              html.text(case offer.opened.progress {
                ticket_rule.Sending -> "Sending"
                ticket_rule.Resting -> "Send answer"
              }),
            ],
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

/// Whether a control ends the ticket, which puts it at the foot of the pane.
type Weight {
  Forward
  Final
}

/// The weight of a control, or none for the answer, which the card draws.
fn weight(control: Control) -> Option(Weight) {
  case control {
    ticket_rule.Answer(_) -> None
    ticket_rule.Retry
    | ticket_rule.Recheck
    | ticket_rule.Publish
    | ticket_rule.Land -> Some(Forward)
    ticket_rule.Close | ticket_rule.Stop -> Some(Final)
  }
}

/// "Your move": the acts that carry the work on, or the confirmation of one that
/// was pressed. A page that may not operate draws words and no button.
fn move(offer: Offer(message)) -> Element(message) {
  case offer.standing {
    ticket_rule.Watching ->
      html.p([attribute.class("inbox-meta")], [
        html.text("Only the owner's operating page can act on a ticket."),
      ])
    ticket_rule.Operating ->
      case acts(offer, Forward) {
        Some(drawn) -> parts.section("Your move", [drawn])
        None -> element.none()
      }
  }
}

/// Close and Stop, as quiet actions at the end of the pane.
fn ending(offer: Offer(message)) -> Element(message) {
  case offer.standing, acts(offer, Final) {
    ticket_rule.Operating, Some(drawn) ->
      html.div([attribute.class("ticket-end")], [drawn])
    ticket_rule.Operating, None | ticket_rule.Watching, _ -> element.none()
  }
}

/// The buttons of one weight, or the confirmation when one of that weight was
/// pressed and the daemon still lists it. None when there is nothing to draw.
fn acts(offer: Offer(message), wanted: Weight) -> Option(Element(message)) {
  let buttons =
    list.filter(offer.controls, fn(control) { weight(control) == Some(wanted) })

  // A confirmation replaces the buttons beside it, where the press was made.
  case offer.opened.confirm, buttons {
    ticket_rule.Asked(control), _ ->
      case
        weight(control) == Some(wanted),
        list.contains(offer.controls, control),
        buttons
      {
        True, True, _ -> Some(confirmation(offer, control))
        _, _, [] -> None
        _, _, [_, ..] -> Some(buttons_row(offer, buttons))
      }
    ticket_rule.Unasked, [] -> None
    ticket_rule.Unasked, [_, ..] -> Some(buttons_row(offer, buttons))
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
              attribute.class(case recommended, weight(control) {
                True, _ -> "inbox-primary"
                False, Some(Final) -> "inbox-btn ticket-quiet"
                False, Some(Forward) | False, None -> "inbox-btn"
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
