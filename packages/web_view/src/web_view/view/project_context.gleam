//// The side column's Context tab.
////
//// Context is what every thread of the project is given: the owner's
//// instructions and the shared files (protocol-change/151), with the pinned
//// files first. The project's own name and the way to archive it are drawn by the
//// same offer under the settings' "General" heading (`general`).
////
//// A file says who saved it, and its name goes into text nodes only; the
//// buttons carry messages the server built. Opening one shows it in the viewer
//// (`view/project_viewer`).
////
//// ## Flow
////
//// `view` → `instructions` / `files`, and `general` for the settings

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
import web_view/project_place.{type File, type Files, type Record}
import web_view/view/form_fields

/// What the tab is given.
pub type Offer(message) {
  Offer(
    /// The record, or none before it was read.
    record: Option(Record),
    /// The files, or none before they were read.
    files: Option(Files),
    /// The time of the last read.
    now: Int,
    /// The messages the controls send.
    acts: Acts(message),
    /// What the daemon last said of a change.
    note: Element(message),
    /// Whether the page is asking to confirm an archive.
    archiving: Confirming,
  )
}

/// Whether a confirmation is showing.
pub type Confirming {
  /// Nothing is asked.
  Settled

  /// The page asks for a second press.
  Asking
}

/// The messages of the tab's controls.
pub type Acts(message) {
  Acts(
    open: fn(String) -> message,
    rename: fn(String) -> message,
    instruct: fn(String) -> message,
    archive: message,
    archive_confirmed: message,
    kept: message,
  )
}

/// The Context tab.
///
/// ## Examples
///
/// ```gleam
/// // project_context.view(offer)
/// ```
pub fn view(offer: Offer(message)) -> List(Element(message)) {
  [
    offer.note,
    instructions(offer),
    files(offer),
  ]
}

/// The instructions card: the text in force and the form that replaces it.
fn instructions(offer: Offer(message)) -> Element(message) {
  case offer.record {
    None ->
      card("Instructions", [
        quiet("The project's record has not been read."),
      ])
    Some(record) ->
      card("Instructions", [
        case string.trim(record.instructions) {
          "" ->
            quiet(
              "None yet. What you write here goes to every thread that starts afterwards.",
            )
          text ->
            html.pre([attribute.class("ctx-instructions")], [html.text(text)])
        },
        // The form is keyed by the revision, so a saved write closes it and
        // fills it with the text now in force.
        keyed.div([], [
          #(
            "instructions-" <> int.to_string(record.revision),
            html.details([attribute.class("ctx-edit")], [
              html.summary([], [html.text("Edit instructions")]),
              html.form(
                [
                  event.on(
                    "submit",
                    form_fields.one("instructions", offer.acts.instruct),
                  )
                  |> event.prevent_default,
                ],
                [
                  html.textarea(
                    [
                      attribute.name("instructions"),
                      attribute.class("ctx-textarea"),
                      attribute.aria_label("Instructions"),
                      attribute.attribute("rows", "8"),
                      attribute.attribute("maxlength", "16000"),
                    ],
                    record.instructions,
                  ),
                  html.button(
                    [
                      attribute.type_("submit"),
                      attribute.class("inbox-btn"),
                    ],
                    [html.text("Save instructions")],
                  ),
                ],
              ),
            ]),
          ),
        ]),
      ])
  }
}

/// The shared files, pinned ones first.
fn files(offer: Offer(message)) -> Element(message) {
  // An unread list is said to be unread, never shown as empty.
  case offer.files {
    None ->
      card("Shared files", [quiet("The shared files have not been read.")])
    Some(found) -> {
      let #(pinned, others) = project_place.pinned_first(found.files)

      card("Shared files", case found.files {
        [] -> [
          quiet(
            "None yet. A thread saves a file here with project_file_save, and every other thread can read it.",
          ),
        ]
        _ ->
          list.flatten([
            listed(offer, "Pinned", pinned),
            listed(offer, "All files", others),
            case found.rest {
              project_place.MoreThanShown -> [
                quiet(
                  "Showing the first "
                  <> int.to_string(list.length(found.files))
                  <> " of "
                  <> int.to_string(found.count)
                  <> " files.",
                ),
              ]
              project_place.AllListed -> []
            },
          ])
      })
    }
  }
}

/// One group of file rows under a small heading.
fn listed(
  offer: Offer(message),
  heading: String,
  files: List(File),
) -> List(Element(message)) {
  case files {
    [] -> []
    _ -> [
      html.p([attribute.class("ctx-sub")], [html.text(heading)]),
      html.ul(
        [attribute.class("ctx-files")],
        list.map(files, fn(each) {
          html.li([], [
            html.button(
              [
                attribute.type_("button"),
                attribute.class("ctx-file"),
                event.on_click(offer.acts.open(each.name)),
              ],
              [
                html.span([attribute.class("ctx-file-name")], [
                  html.text(each.name),
                ]),
                html.span([attribute.class("ctx-file-meta")], [
                  html.text(meta(each, offer.now)),
                ]),
              ],
            ),
          ])
        }),
      ),
    ]
  }
}

/// Who saved a file, how long ago and how large it is.
fn meta(file: File, now: Int) -> String {
  // A save with no time shows no age.
  let age = case file.saved_ms {
    Some(_) -> " · " <> board.age_words(file.saved_ms, now)
    None -> ""
  }

  "saved by "
  <> file.saved_by
  <> age
  <> " · "
  <> project_place.size_words(file.size)
}

/// The project's name and its archive, which the settings draw under
/// "General".
///
/// ## Examples
///
/// ```gleam
/// // project_context.general(offer)
/// ```
pub fn general(offer: Offer(message)) -> Element(message) {
  html.div([attribute.class("settings-general")], [
    case offer.record {
      Some(record) ->
        keyed.div([], [
          #(
            "rename-" <> int.to_string(record.revision),
            html.form(
              [
                attribute.class("ctx-rename"),
                event.on("submit", form_fields.one("name", offer.acts.rename))
                  |> event.prevent_default,
              ],
              [
                // The box starts empty: the name in force is the folder's when
                // nobody gave one, and a path is never an attribute.
                html.input([
                  attribute.type_("text"),
                  attribute.name("name"),
                  attribute.class("composer-typed"),
                  attribute.aria_label("New name"),
                  attribute.placeholder("New name"),
                  attribute.attribute("maxlength", "128"),
                  attribute.autocomplete("off"),
                ]),
                html.button(
                  [attribute.type_("submit"), attribute.class("inbox-btn")],
                  [html.text("Rename")],
                ),
              ],
            ),
          ),
        ])
      None -> element.none()
    },
    case offer.archiving {
      Settled ->
        html.button(
          [
            attribute.type_("button"),
            attribute.class("inbox-btn ctx-archive"),
            event.on_click(offer.acts.archive),
          ],
          [html.text("Archive project")],
        )
      Asking ->
        html.div([attribute.class("ctx-confirm")], [
          quiet(
            "Archiving stops the router. The threads' sessions stay, and `loom project restore` brings it back.",
          ),
          html.div([attribute.class("inbox-acts")], [
            html.button(
              [
                attribute.type_("button"),
                attribute.class("inbox-btn"),
                event.on_click(offer.acts.archive_confirmed),
              ],
              [html.text("Archive it")],
            ),
            html.button(
              [
                attribute.type_("button"),
                attribute.class("inbox-btn"),
                event.on_click(offer.acts.kept),
              ],
              [html.text("Keep it")],
            ),
          ]),
        ])
    },
  ])
}

/// A titled block of the tab.
fn card(title: String, body: List(Element(message))) -> Element(message) {
  html.section([attribute.class("ctx-card")], [
    html.h3([attribute.class("ctx-title")], [html.text(title)]),
    ..body
  ])
}

/// A quiet sentence.
fn quiet(words: String) -> Element(message) {
  html.p([attribute.class("ctx-quiet")], [html.text(words)])
}
