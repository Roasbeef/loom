//// The viewer a shared file opens in, over the whole page, with the
//// conversation it came from docked beside it.
////
//// The bar at the top carries the file's type, name and age, the way to keep
//// it or take it off the list, a download and the close button. A picture is
//// drawn from the daemon's own address and can be enlarged. A text file is
//// drawn in blocks, and each block can be commented on; the comment goes out
//// as an ordinary message (`project_remarks`).
////
//// A file is a thread's words as often as the owner's. Its text is drawn as
//// text nodes or the closed Markdown tree. Its name goes into text nodes only.
//// The one address the view builds, for the picture and the download, is made
//// of the project's id and a version number, both the daemon's.
////
//// The conversation is not drawn here: it is the page's own column, which the
//// stylesheet moves beside this one, so what was being typed there stays.
////
//// ## Flow
////
//// `view` → `bar` → `body` → `picture` / `document` → `comment_box`, then `sent_list`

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
import web_view/markdown_view
import web_view/project_page
import web_view/project_place.{type File}
import web_view/project_remarks
import web_view/projects
import web_view/view/form_fields

/// What the viewer is given.
pub type Offer(message) {
  Offer(
    /// The project's id, which the file's address names.
    project: String,
    /// The open file.
    opened: project_place.Opened,
    /// Its row of the list, when the list holds it.
    found: Option(File),
    /// The time of the last read.
    now: Int,
    /// Where the conversation is.
    dock: project_page.Dock,
    /// How large a picture is drawn.
    zoom: project_page.Zoom,
    /// The comments on the project's documents.
    comments: project_remarks.Comments,
    /// Who a comment on this file would go to.
    recipient: project_remarks.Recipient,
    /// The file whose removal is being confirmed, if any.
    removing: Option(String),
    /// What the daemon last said of a change.
    note: Element(message),
    /// The message a control sends.
    act: fn(project_page.Act) -> message,
    /// The message that opens a ticket's thread.
    thread: fn(String) -> message,
  )
}

/// The address a shared file's bytes are served at, relative to the page's own.
///
/// ## Examples
///
/// ```gleam
/// assert project_viewer.address("p-1", 3) == "projects/p-1/files/3"
/// ```
pub fn address(project: String, version: Int) -> String {
  "projects/" <> project <> "/files/" <> int.to_string(version)
}

/// Whether a name is one of the picture types the daemon serves as a picture.
///
/// ## Examples
///
/// ```gleam
/// assert project_viewer.is_picture("Shot.PNG")
/// assert !project_viewer.is_picture("a.svg")
/// ```
pub fn is_picture(name: String) -> Bool {
  let lower = string.lowercase(name)
  list.any([".png", ".jpg", ".jpeg", ".gif", ".webp"], string.ends_with(
    lower,
    _,
  ))
}

/// The file's ending in capitals, as the bar's tag says it.
///
/// ## Examples
///
/// ```gleam
/// assert project_viewer.kind("notes/a.md") == "MD"
/// assert project_viewer.kind("Makefile") == "FILE"
/// ```
pub fn kind(name: String) -> String {
  case list.reverse(string.split(name, ".")) {
    [ending, _, ..] ->
      case string.length(ending) <= 5 && !string.contains(ending, "/") {
        True -> string.uppercase(ending)
        False -> "FILE"
      }
    [_] | [] -> "FILE"
  }
}

/// The viewer.
///
/// ## Examples
///
/// ```gleam
/// // project_viewer.view(offer)
/// ```
pub fn view(offer: Offer(message)) -> Element(message) {
  html.div(
    [
      attribute.class("viewer"),
      attribute.role("dialog"),
      attribute.aria_label("Shared file"),
    ],
    [bar(offer), body(offer), sent_list(offer)],
  )
}

/// The viewer's one row: close, the file's name, the way to the chat and a
/// menu holding what is done to the file, with who saved it.
fn bar(offer: Offer(message)) -> Element(message) {
  let name = offer.opened.name

  // A file the list does not hold has no age to say.
  let meta = case offer.found {
    Some(file) -> age_line(file, offer.now)
    None -> ""
  }

  html.header([attribute.class("viewer-bar")], [
    close_button(offer),
    html.h2([attribute.class("viewer-name")], [html.text(name)]),
    element.fragment(dock_buttons(offer)),
    html.details([attribute.class("viewer-menu")], [
      html.summary(
        [
          attribute.class("viewer-button"),
          attribute.aria_label("File actions"),
        ],
        [html.text("⋯")],
      ),
      html.div([attribute.class("viewer-tools")], [
        html.p([attribute.class("viewer-age")], [
          html.span([attribute.class("viewer-kind")], [html.text(kind(name))]),
          html.text(" " <> meta),
        ]),
        ..tools(offer)
      ]),
    ]),
  ])
}

/// Who saved a file, how long ago and how large it is.
fn age_line(file: File, now: Int) -> String {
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

/// The menu's controls: pin, remove and download.
fn tools(offer: Offer(message)) -> List(Element(message)) {
  // Pin, remove and download need the file's row.
  let kept = case offer.found {
    Some(file) -> file_controls(offer, file)
    None -> []
  }

  // Pin, remove and download need the file's row.
  let download = case offer.found {
    Some(file) if file.version > 0 -> [
      html.a(
        [
          attribute.class("viewer-button"),
          attribute.href(address(offer.project, file.version)),
          attribute.attribute("download", ""),
          attribute.aria_label("Download"),
          attribute.title("Download"),
        ],
        [html.text("Download")],
      ),
    ]
    Some(_) | None -> []
  }

  list.append(kept, download)
}

/// The button that leaves the viewer.
fn close_button(offer: Offer(message)) -> Element(message) {
  html.button(
    [
      attribute.type_("button"),
      attribute.class("viewer-button viewer-close"),
      attribute.aria_label("Close file"),
      event.on_click(offer.act(project_page.FileClosed)),
    ],
    [html.text("✕")],
  )
}

/// The ways to move the conversation. A wide screen shows or hides it beside
/// the file; a narrow one puts it over the file, and its own close button
/// comes back. The stylesheet draws the button that fits.
fn dock_buttons(offer: Offer(message)) -> List(Element(message)) {
  // The wide button asks for the opposite of what shows now.
  let #(words, wide) = case offer.dock {
    project_page.ChatHidden -> #("Show chat", project_page.AsFits)
    project_page.AsFits | project_page.ChatShown -> #(
      "Hide chat",
      project_page.ChatHidden,
    )
  }

  let button = fn(class, words, dock) {
    html.button(
      [
        attribute.type_("button"),
        attribute.class("viewer-button " <> class),
        event.on_click(offer.act(project_page.Docked(dock))),
      ],
      [html.text(words)],
    )
  }

  [
    button("viewer-wide", words, wide),
    button("viewer-narrow", "Chat", project_page.ChatShown),
  ]
}

/// Pin and remove, with the second press removal asks for.
fn file_controls(offer: Offer(message), file: File) -> List(Element(message)) {
  let button = fn(words, act) {
    html.button(
      [
        attribute.type_("button"),
        attribute.class("viewer-button"),
        event.on_click(offer.act(act)),
      ],
      [html.text(words)],
    )
  }

  // The button offers the opposite of how the file stands.
  let pin = case file.pin {
    projects.Pinned ->
      button("Unpin", project_page.PinChosen(file.name, projects.Unpinned))
    projects.Unpinned ->
      button("Pin", project_page.PinChosen(file.name, projects.Pinned))
  }

  // Removal is a second press.
  case offer.removing {
    Some(named) if named == file.name -> [
      button("Remove it", project_page.RemoveConfirmed(file.name)),
      button("Keep it", project_page.Kept),
    ]
    Some(_) | None -> [
      pin,
      button("Remove", project_page.RemoveAsked(file.name)),
    ]
  }
}

/// The file, or why it is not drawn.
fn body(offer: Offer(message)) -> Element(message) {
  // A picture is drawn from its address, whatever the text read said.
  let shown = case offer.found, is_picture(offer.opened.name) {
    Some(file), True if file.version > 0 -> picture(offer, file)
    _, _ -> document(offer)
  }

  html.div([attribute.class("viewer-body")], [offer.note, shown])
}

/// A picture, with the buttons that change its size.
fn picture(offer: Offer(message), file: File) -> Element(message) {
  // The size steps up and down, and stops at each end.
  let #(class, smaller, larger) = case offer.zoom {
    project_page.Fitted -> #(
      "viewer-image viewer-fit",
      None,
      Some(project_page.Actual),
    )
    project_page.Actual -> #(
      "viewer-image viewer-actual",
      Some(project_page.Fitted),
      Some(project_page.Double),
    )
    project_page.Double -> #(
      "viewer-image viewer-double",
      Some(project_page.Actual),
      None,
    )
  }

  let button = fn(words, label, size: Option(project_page.Zoom)) {
    html.button(
      [
        attribute.type_("button"),
        attribute.class("viewer-button"),
        attribute.aria_label(label),
        case size {
          Some(size) -> event.on_click(offer.act(project_page.Zoomed(size)))
          None -> attribute.disabled(True)
        },
      ],
      [html.text(words)],
    )
  }

  html.div([attribute.class("viewer-picture")], [
    html.div([attribute.class("viewer-canvas")], [
      html.img([
        attribute.class(class),
        attribute.src(address(offer.project, file.version)),
        attribute.alt("Shared picture"),
      ]),
    ]),
    html.div([attribute.class("viewer-zoom")], [
      button("−", "Zoom out", smaller),
      button("+", "Zoom in", larger),
    ]),
  ])
}

/// A text file in the blocks a person can comment on.
fn document(offer: Offer(message)) -> Element(message) {
  // Why there is no text is said in its place.
  case offer.opened {
    project_place.Reading(_) -> said("Reading the file.")
    project_place.Read(name:, content: projects.FileText(text:)) -> {
      let markdown = string.ends_with(string.lowercase(name), ".md")
      let blocks =
        list.index_map(project_remarks.passages(text), fn(passage, index) {
          #(int.to_string(index), block(offer, markdown, passage, index))
        })

      keyed.div([attribute.class("viewer-page")], blocks)
    }
    project_place.Read(content: projects.FileUnshown(words:), ..) -> said(words)
    project_place.Read(content: projects.FileGone, ..) ->
      said("This file is no longer in the project.")
  }
}

/// A quiet sentence in the middle of the viewer.
fn said(words: String) -> Element(message) {
  html.p([attribute.class("viewer-said")], [html.text(words)])
}

/// One block, its comment button, and the box when the block is the one picked.
fn block(
  offer: Offer(message),
  markdown: Bool,
  passage: String,
  index: Int,
) -> Element(message) {
  // Markdown is drawn as Markdown, anything else as its lines.
  let drawn = case markdown {
    True ->
      html.div([attribute.class("markdown")], markdown_view.quoted(passage))
    False -> html.pre([attribute.class("viewer-text")], [html.text(passage)])
  }

  // The box stands under the block it is about.
  let box = case offer.comments.open {
    Some(draft)
      if draft.block == index && draft.subject.name == offer.opened.name
    -> comment_box(offer, draft)
    Some(_) | None -> element.none()
  }

  // A tap focuses the block, which is what shows its comment button on a
  // screen with no pointer to hover with.
  html.div([attribute.class("viewer-block"), attribute.tabindex(0)], [
    drawn,
    html.button(
      [
        attribute.type_("button"),
        attribute.class("viewer-comment"),
        attribute.aria_label("Comment on this block"),
        attribute.title("Comment on this"),
        event.on_click(offer.act(project_page.PassagePicked(index))),
      ],
      [html.text("✎")],
    ),
    box,
  ])
}

/// The box a comment is written in, under the passage it is about.
fn comment_box(
  offer: Offer(message),
  draft: project_remarks.Draft,
) -> Element(message) {
  keyed.div([attribute.class("viewer-remark")], [
    #(
      "comment-" <> int.to_string(offer.comments.count),
      html.form(
        [
          event.on(
            "submit",
            form_fields.one("comment", fn(text) {
              offer.act(project_page.Commented(text))
            }),
          )
          |> event.prevent_default,
        ],
        [
          html.p([attribute.class("viewer-quote")], [
            html.text("“" <> draft.quote <> "”"),
          ]),
          html.textarea(
            [
              attribute.name("comment"),
              attribute.class("viewer-box"),
              attribute.aria_label("Comment text"),
              attribute.placeholder("Comment on this passage"),
              attribute.attribute("rows", "3"),
            ],
            "",
          ),
          html.div([attribute.class("viewer-remark-foot")], [
            html.span([attribute.class("viewer-goes")], [
              html.text("Goes to " <> project_remarks.name_of(offer.recipient)),
            ]),
            html.button(
              [
                attribute.type_("button"),
                attribute.class("viewer-button"),
                event.on_click(offer.act(project_page.CommentClosed)),
              ],
              [html.text("Cancel")],
            ),
            html.button(
              [
                attribute.type_("submit"),
                attribute.class("viewer-button viewer-send"),
              ],
              [html.text("Send Comment")],
            ),
          ]),
        ],
      ),
    ),
  ])
}

/// The last comments on this file, and what became of each.
fn sent_list(offer: Offer(message)) -> Element(message) {
  let listed =
    list.filter(offer.comments.remarks, fn(each) {
      each.subject.name == offer.opened.name
    })

  // Only the last four are drawn, so the file keeps the room.
  case list.reverse(listed) {
    [] -> element.none()
    newest ->
      html.ul(
        [attribute.class("viewer-sent"), attribute.aria_label("Comments sent")],
        list.map(list.reverse(list.take(newest, 4)), sent_row(offer, _)),
      )
  }
}

/// One comment that went, is going or did not go.
fn sent_row(
  offer: Offer(message),
  remark: project_remarks.Remark,
) -> Element(message) {
  let name = project_remarks.name_of(remark.to)

  // The state's words, and the colour of a failure.
  let #(words, class) = case remark.state {
    project_remarks.Sending -> #("Sending to " <> name <> "…", "viewer-state")
    project_remarks.Sent -> #("Sent to " <> name, "viewer-state")
    project_remarks.Unsent(words:) -> #(words, "viewer-state viewer-failed")
  }

  let button = fn(words, message) {
    html.button(
      [
        attribute.type_("button"),
        attribute.class("viewer-button"),
        event.on_click(message),
      ],
      [html.text(words)],
    )
  }
  let dismiss = button("✕", offer.act(project_page.CommentDismissed(remark.id)))

  // A thread that was told can be opened; a comment that did not go can be
  // sent again.
  let acts = case remark.state, remark.to {
    project_remarks.Sending, _ -> []
    project_remarks.Sent, project_remarks.ToThread(ticket:, ..) -> [
      button("View Thread", offer.thread(ticket)),
      dismiss,
    ]
    project_remarks.Sent, project_remarks.ToProject(_) -> [dismiss]
    project_remarks.Unsent(_), _ -> [
      button("Send Again", offer.act(project_page.CommentResent(remark.id))),
      dismiss,
    ]
  }

  html.li([attribute.class("viewer-sent-row")], [
    html.div([attribute.class("viewer-sent-words")], [
      html.span([attribute.class("viewer-sent-text")], [
        html.text(remark.text),
      ]),
      html.span([attribute.class(class)], [html.text(words)]),
    ]),
    ..acts
  ])
}
