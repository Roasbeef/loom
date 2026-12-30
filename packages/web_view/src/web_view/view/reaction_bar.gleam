//// The emoji under a message, and the control that adds one
//// (protocol-change/152).
////
//// A mark is a chip with the emoji and how many left it. Pressing a chip adds
//// the owner's mark or takes it back. The add control opens a row of the
//// picker's emoji; it is a `details` element, so the browser opens and closes
//// it and no message travels for that. The bar is keyed by how many presses
//// have settled, so a press from the picker leaves the picker closed.
////
//// An emoji is text a model may have chosen and a thread's title is text a
//// stranger may have written, so both are drawn as text nodes. The handlers
//// carry the message's address, which the server drew into them.
////
//// ## Flow
////
//// `view` → `chip` / `picker`

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import lustre/attribute
import lustre/element.{type Element}
import lustre/element/html
import lustre/element/keyed
import lustre/event
import session_view/project_reactions.{type Change, type Mark}

/// What the bar draws from, shared by every message of a page.
pub type Offer(message) {
  Offer(
    /// What a press sends, given the message's target word, the emoji and the
    /// change. None on a page that may not react, which draws the marks only.
    press: Option(fn(String, String, Change) -> message),
    /// The presses with the daemon, as target and emoji.
    pressing: List(#(String, String)),
    /// What the daemon last refused: the target and its words.
    refused: Option(#(String, String)),
    /// How many presses have settled, which keys the bar.
    settled: Int,
    /// The title of a ticket, which names its worker's mark.
    title: fn(String) -> Result(String, Nil),
  )
}

/// The bar of one message. A page that may not react draws nothing for a
/// message with no mark.
///
/// ## Examples
///
/// ```gleam
/// // reaction_bar.view(offer, "line:4", [])
/// ```
pub fn view(
  offer: Offer(message),
  target: String,
  marks: List(Mark),
) -> Element(message) {
  // A page that cannot react to an unmarked message has nothing to say.
  case offer.press, marks {
    None, [] -> element.none()
    _, _ -> {
      // A refusal is said under the message it was about.
      let refusal = case offer.refused {
        Some(#(on, words)) if on == target -> [
          #(
            "refused",
            html.span(
              [attribute.class("react-refused"), attribute.role("status")],
              [
                html.text(words),
              ],
            ),
          ),
        ]
        Some(_) | None -> []
      }

      let chips =
        list.map(marks, fn(mark) {
          #("mark-" <> mark.emoji, chip(offer, target, mark))
        })

      // Only a page that may react is offered the picker.
      let adding = case offer.press {
        Some(press) -> [
          #(
            "add-" <> int.to_string(offer.settled),
            picker(offer, target, marks, press),
          ),
        ]
        None -> []
      }

      // The marks first, then the way to add one.
      keyed.div(
        [attribute.class("react-bar")],
        list.flatten([chips, adding, refusal]),
      )
    }
  }
}

/// One mark: the emoji, the count, and who, for a reader that hears the page.
fn chip(offer: Offer(message), target: String, mark: Mark) -> Element(message) {
  let mine = project_reactions.is_mine(mark)
  let inside = [
    html.span([attribute.class("react-emoji")], [html.text(mark.emoji)]),
    html.span([attribute.class("react-count")], [
      html.text(int.to_string(list.length(mark.by))),
    ]),
    html.span([attribute.class("react-who")], [
      html.text(project_reactions.reactors(mark.by, offer.title)),
    ]),
  ]

  // The owner's own mark is drawn as chosen.
  let class =
    attribute.class(case mine {
      True -> "react-chip react-mine"
      False -> "react-chip"
    })

  // A chip is a button only where a press can do something.
  case offer.press {
    None -> html.span([class], inside)
    Some(press) -> {
      // A press on the owner's own mark takes it back.
      let change = case mine {
        True -> project_reactions.Remove
        False -> project_reactions.Add
      }

      html.button(
        [
          attribute.type_("button"),
          class,
          attribute.aria_pressed(case mine {
            True -> "true"
            False -> "false"
          }),
          attribute.disabled(
            list.contains(offer.pressing, #(target, mark.emoji)),
          ),
          event.on_click(press(target, mark.emoji, change)),
        ],
        inside,
      )
    }
  }
}

/// The add control and its row of emoji. One the owner already left is shown as
/// chosen, and pressing it takes it back.
fn picker(
  offer: Offer(message),
  target: String,
  marks: List(Mark),
  press: fn(String, String, Change) -> message,
) -> Element(message) {
  // One button for each emoji on offer.
  let choices =
    list.map(project_reactions.picker, fn(emoji) {
      let mine =
        list.any(marks, fn(mark) {
          mark.emoji == emoji && project_reactions.is_mine(mark)
        })

      // Pressing a chosen one takes it back.
      let change = case mine {
        True -> project_reactions.Remove
        False -> project_reactions.Add
      }

      html.button(
        [
          attribute.type_("button"),
          attribute.class(case mine {
            True -> "react-choice react-mine"
            False -> "react-choice"
          }),
          attribute.disabled(list.contains(offer.pressing, #(target, emoji))),
          event.on_click(press(target, emoji, change)),
        ],
        [html.text(emoji)],
      )
    })

  html.details([attribute.class("react-add")], [
    html.summary([attribute.aria_label("Add a reaction")], [html.text("☺+")]),
    html.div([attribute.class("react-picker")], choices),
  ])
}
