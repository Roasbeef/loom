//// A project's page: what the owner holds of one project besides its tickets
//// (protocol-change/106, the addendum on the project page).
////
//// The page shows the project's router and what it decided lately, the project's
//// tickets by stage, a composer that posts a request to the router, and the
//// project's own settings with a form that changes them. The board it draws from
//// is the page's own (`Model.boards`), so this module holds only what the page
//// adds: the settings last read, whether a request is out, and what the page last
//// said. It is pure. The home owns the effects, and `view/project_page` draws the
//// state.
////
//// ## Settings
////
//// The form has five fields, `check`, `setup`, `max_workers`,
//// `protected_paths` and `workers_on`, and the daemon's own rules judge every value, so a refusal
//// is the file's words. `changes` turns what the owner typed into the changes the
//// daemon takes, and sends only a key whose text differs from the value in force:
//// an unchanged form writes nothing, and a blank box gives a key the project holds
//// back to `loom.toml`. Publishing is not a field. It is a pair of buttons because
//// turning it on must name the URL the daemon showed, and `publishing` builds that
//// write.
////
//// ## Flow
////
//// `open` → `settings_heard` → `changes` → `settings_settled`, and `posting` →
//// `post_settled`
////
//// 1. `open` starts a page for a project, before its settings have been read.
//// 2. `settings_heard` takes a read of the settings, which decode totally.
//// 3. `changes` and `publishing` turn the form into a write, and
////    `settings_settled` takes the daemon's word on it.
//// 4. `posting` takes the composer's text and `post_settled` the daemon's word.
////
//// ## Examples
////
//// ```gleam
//// let page = project_page.open("p1", 1000)
//// assert page.settings == project_page.Unread
//// ```

import core/json.{type JsonValue}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import session_view/project_board as board
import session_view/project_held
import session_view/project_notebook
import session_view/project_routine.{type Routine}
import session_view/project_settings_view.{type Settings, FromProject}
import web_view/project_place
import web_view/project_remarks
import web_view/projects

/// The most bytes of a request the page sends. The daemon takes more; this is
/// the size of a request typed into a box.
pub const request_limit = 8192

/// One project's page.
pub type Page {
  Page(
    /// The project's id, a value of a board the page holds.
    project: String,
    /// The moment this visit opened, in milliseconds. It keeps one visit's request
    /// ids apart from every other's, because the daemon keeps an id as the
    /// durable key of its request and a repeated one records nothing.
    opened: Int,
    /// What the page knows of the settings.
    settings: Reading,
    /// Whether a request is with the daemon.
    composing: Composing,
    /// How many requests the page has sent. It keys the composer's box, so a
    /// recorded request leaves an empty box and a refused one keeps its text,
    /// and it makes the request id of the next.
    sent: Int,
    /// What the page last said, or nothing.
    notice: Option(Note),
    /// The recorded triggers of one rule that want a label, as last read, or
    /// none before the person asked for them.
    labels: Option(board.Labels),
    /// The routine whose program the person opened, as last read, or none.
    routine: Option(Routine),
    /// The rule whose live verdict the person has asked for and not yet
    /// confirmed. The confirmation states the number of model calls.
    confirming: Option(String),
    /// What the right pane shows. It is the page's own, and a refresh of the
    /// board replaces the tickets and leaves it alone.
    right: Right,
    /// Which pane a narrow screen shows.
    reveal: Reveal,
    /// What the page last said about a request it posted, drawn under the
    /// request box. Settings and rules have their own notice.
    request_note: Option(Note),
    /// What the daemon last refused of one rule, with the rule's name. It is drawn
    /// beside that rule and kept until the person acts on that rule again.
    rule_note: Option(#(String, Note)),
    /// The conversation, the record and the files the page has read.
    held: project_place.Holdings,
    /// What the person was asked to confirm, or nothing.
    asking: Asking,
    /// What the daemon last said of a change to the record or the files.
    place_note: Option(Note),
    /// The shared file the viewer is showing over the page, if any.
    viewing: Option(String),
    /// Whether the conversation is docked beside the viewer.
    dock: Dock,
    /// How large the viewer draws a picture.
    zoom: Zoom,
    /// The comments on the project's documents.
    comments: project_remarks.Comments,
  )
}

/// What a confirmation the page shows would do.
pub type Asking {
  /// Nothing is waiting to be confirmed.
  Idle

  /// Archive the project.
  AskingArchive

  /// Take a shared file off the list.
  AskingRemove(
    /// The file's name.
    name: String,
  )
}

/// Where the conversation is while the viewer is open.
pub type Dock {
  /// Beside the file on a wide screen, and hidden on a narrow one.
  AsFits

  /// Shown: beside the file, or in its place on a narrow screen.
  ChatShown

  /// Hidden.
  ChatHidden
}

/// How large a picture is drawn.
pub type Zoom {
  /// Fitted to the viewer.
  Fitted

  /// Its own size.
  Actual

  /// Twice its size.
  Double
}

/// What the right pane shows, chosen from the left pane's links.
pub type Right {
  /// The tickets, grouped by whose move it is. A page opens on it.
  Threads

  /// The instructions, the shared files and the project's own name.
  Context

  /// The ticket whose id the left pane's row carries, drawn by the inbox's own
  /// ticket pane. A ticket the board no longer holds is drawn as a sentence.
  Ticket(
    /// The ticket's id, a value of the project's board.
    ticket: String,
  )

  /// What the router decided lately.
  Activity

  /// The project's settings, its sources and its rules.
  Settings
}

/// Which pane is the page on a narrow screen, where the two panes do not fit
/// side by side. A wide screen shows both whatever this says.
pub type Reveal {
  /// The left pane covers the right.
  ListShown

  /// The right pane covers the left, with its own Back.
  PaneShown
}

/// Chooses what the right pane shows, and shows it on a narrow screen.
///
/// ## Examples
///
/// ```gleam
/// let page = project_page.choose(project_page.open("p1", 1), project_page.Settings)
/// assert page.right == project_page.Settings
/// assert page.reveal == project_page.PaneShown
/// ```
pub fn choose(page: Page, right: Right) -> Page {
  // A confirmation belongs to the pane it was asked on, and choosing a pane
  // leaves the viewer.
  Page(..view_closed(page), right:, reveal: PaneShown)
}

/// Opens the viewer on a shared file, over whatever the page shows. The file
/// is read again each time, and the conversation starts where it fits.
///
/// ## Examples
///
/// ```gleam
/// let page = project_page.view_file(project_page.open("p1", 1), "a.md")
/// assert page.viewing == Some("a.md")
/// ```
pub fn view_file(page: Page, name: String) -> Page {
  let held =
    project_place.Holdings(..page.held, file: Some(project_place.Reading(name)))

  Page(
    ..page,
    held:,
    viewing: Some(name),
    dock: AsFits,
    zoom: Fitted,
    comments: project_remarks.close(page.comments),
    asking: Idle,
    place_note: None,
  )
}

/// Closes the viewer, which leaves the page as it was under it.
///
/// ## Examples
///
/// ```gleam
/// let page = project_page.view_closed(project_page.open("p1", 1))
/// assert page.viewing == None
/// ```
pub fn view_closed(page: Page) -> Page {
  Page(
    ..page,
    held: project_place.Holdings(..page.held, file: None),
    viewing: None,
    comments: project_remarks.close(page.comments),
    asking: Idle,
    place_note: None,
  )
}

/// The right pane's Back on a narrow screen: the left pane again. The choice
/// the right pane holds is kept.
///
/// ## Examples
///
/// ```gleam
/// let page = project_page.choose(project_page.open("p1", 1), project_page.Settings)
/// assert project_page.list_shown(page).reveal == project_page.ListShown
/// ```
pub fn list_shown(page: Page) -> Page {
  Page(..page, reveal: ListShown)
}

/// What a press of the project page's own controls asks for: the ones on the
/// conversation, the instructions, the name and the shared files.
pub type Act {
  /// Read the page of the conversation above the one shown.
  OlderAsked

  /// Give the project this name.
  Renamed(name: String)

  /// Replace the instructions with this text.
  Instructed(instructions: String)

  /// Ask to archive, which shows the confirmation.
  ArchiveAsked

  /// Archive, on the second press.
  ArchiveConfirmed

  /// Decline whatever confirmation is showing.
  Kept

  /// Pin a file or take its pin away.
  PinChosen(name: String, pinning: projects.Pinning)

  /// Ask to remove a file, which shows the confirmation.
  RemoveAsked(name: String)

  /// Remove the file, on the second press.
  RemoveConfirmed(name: String)

  /// Open a shared file in the viewer.
  FileOpened(name: String)

  /// Close the viewer.
  FileClosed

  /// Put the conversation somewhere else while the viewer is open.
  Docked(dock: Dock)

  /// Draw the picture at another size.
  Zoomed(zoom: Zoom)

  /// Comment on a block of the open document, counted from the top.
  PassagePicked(block: Int)

  /// Put the comment box away.
  CommentClosed

  /// Send what was typed in the comment box.
  Commented(text: String)

  /// Send a comment that did not arrive again.
  CommentResent(id: String)

  /// Put a comment away.
  CommentDismissed(id: String)
}

/// Where the read of the settings stands.
pub type Reading {
  /// The read has not answered, or did not decode. The page says so and keeps the
  /// rest of the page usable.
  Unread

  /// The settings as the daemon last sent them.
  Held(
    /// The settings, with the revision a write must echo.
    settings: Settings,
  )
}

/// Whether a request is out.
pub type Composing {
  /// The composer can be used.
  Ready

  /// A request or a settings write is with the daemon, so the page asks nothing
  /// more of it.
  Sending
}

/// What the page last said, in words.
pub type Note {
  /// Something that went well.
  Told(
    /// The words.
    words: String,
  )

  /// Something that did not go through, kept until the next act.
  Refusal(
    /// The words.
    words: String,
  )
}

/// A page for a project, with nothing read yet.
///
/// ## Examples
///
/// ```gleam
/// assert project_page.open("p1", 1000).sent == 0
/// ```
pub fn open(project: String, opened: Int) -> Page {
  Page(
    project:,
    opened:,
    settings: Unread,
    composing: Ready,
    sent: 0,
    notice: None,
    labels: None,
    routine: None,
    confirming: None,
    right: Threads,
    reveal: ListShown,
    request_note: None,
    rule_note: None,
    held: project_place.empty(),
    asking: Idle,
    place_note: None,
    viewing: None,
    dock: AsFits,
    zoom: Fitted,
    comments: project_remarks.none(),
  )
}

/// A read of the settings. A body that does not decode keeps what the page held,
/// and says nothing, because the next read of the board tries again.
///
/// ## Examples
///
/// ```gleam
/// let page = project_page.open("p1", 1000)
/// assert project_page.settings_heard(page, projects.SettingsUnread) == page
/// ```
pub fn settings_heard(page: Page, read: projects.SettingsRead) -> Page {
  case read {
    projects.SettingsHeard(body:) ->
      case project_settings_view.decode_settings(body) {
        Ok(settings) -> Page(..page, settings: Held(settings))
        Error(_) -> page
      }
    projects.SettingsUnread -> page
  }
}

/// What the form's boxes held when it was sent.
pub type Form {
  Form(
    /// The check command.
    check: String,
    /// The setup command.
    setup: String,
    /// The most workers at once, as typed.
    max_workers: String,
    /// The protected path patterns, separated by spaces.
    protected_paths: String,
    /// Where the workers run: `here`, `<executor>/<workspace>` or
    /// `pool:<pool>/<workspace>`.
    workers_on: String,
  )
}

/// The changes a form asks for: a key whose text differs from the value in force,
/// with its words, or none to give a key the project holds back to `loom.toml`
/// when the box was left blank. A form that changes nothing asks for nothing.
///
/// ## Examples
///
/// ```gleam
/// // project_page.changes(settings, project_page.Form("make check", "", "4", "", "here"))
/// ```
pub fn changes(
  settings: Settings,
  form: Form,
) -> List(#(String, Option(List(String)))) {
  list.filter_map(
    [
      #("check", form.check, One),
      #("setup", form.setup, One),
      #("max_workers", form.max_workers, One),
      #("protected_paths", form.protected_paths, Many),
      #("workers_on", form.workers_on, One),
    ],
    fn(each) { change(settings, each.0, each.1, each.2) },
  )
}

/// How many words a key's value holds.
type Shape {
  /// One word: a command or a number, taken whole.
  One

  /// Any number, separated by spaces.
  Many
}

/// One key's change, or nothing when the text is the value in force.
fn change(
  settings: Settings,
  key: String,
  typed: String,
  shape: Shape,
) -> Result(#(String, Option(List(String))), Nil) {
  let held = list.find(settings.settings, fn(each) { each.key == key })

  // The typed text decides whether the key changes, is released or is left alone.
  let current = case held {
    Ok(found) -> string.join(found.value, " ")
    Error(Nil) -> ""
  }

  // The typed text decides whether the key changes, is released or is left alone.
  let source_held = case held {
    Ok(found) -> found.source == FromProject
    Error(Nil) -> False
  }

  let text = string.trim(typed)

  // A blank box releases a key the project holds and leaves any other alone.
  case text == string.trim(current), text {
    True, _ -> Error(Nil)
    False, "" ->
      case source_held {
        True -> Ok(#(key, None))
        False -> Error(Nil)
      }
    False, _ -> Ok(#(key, Some(words(text, shape))))
  }
}

/// The words of a value: the whole text for a command or a number, and each
/// pattern for a list of them.
fn words(text: String, shape: Shape) -> List(String) {
  case shape {
    Many -> string.split(text, " ") |> list.filter(fn(word) { word != "" })
    One -> [text]
  }
}

/// How publishing is to change.
pub type Publishing {
  /// Send verified branches to the project's remote. It names the URL the daemon
  /// showed, which the daemon requires before it turns this on.
  PublishOn

  /// Send nothing outward.
  PublishOff
}

/// The change the one publishing button asks for: turning publishing off while the
/// project publishes, and on otherwise. A project publishes when its `publish`
/// key holds a word other than `off`.
///
/// ## Examples
///
/// ```gleam
/// // project_page.publishing_change(settings) == project_page.PublishOff
/// ```
pub fn publishing_change(settings: Settings) -> Publishing {
  case value_of(settings, "publish") {
    [] | ["off"] -> PublishOn
    [_, ..] -> PublishOff
  }
}

/// The write that sets publishing, and the URL it names: the one the settings
/// showed when turning it on, or nothing when the project has no remote, which
/// the daemon refuses in words.
///
/// ## Examples
///
/// ```gleam
/// // project_page.publishing(settings, project_page.PublishOff)
/// ```
pub fn publishing(
  settings: Settings,
  how: Publishing,
) -> #(List(#(String, Option(List(String)))), Option(String)) {
  case how {
    PublishOn -> #([#("publish", Some(["pull_request"]))], settings.publish_url)
    PublishOff -> #([#("publish", Some(["off"]))], None)
  }
}

/// The model calls one live trial costs for each labelled trigger. It is the
/// daemon's `live_trials`, stated in the confirmation so the person sees the
/// cost before it is spent.
pub const calls_per_label = 3

/// The words that ask a person to confirm a live verdict: how many triggers
/// were labelled, and so about how many model calls the run spends. A replay
/// costs none and unlocks nothing, so this is the only lane the page offers.
///
/// ## Examples
///
/// ```gleam
/// assert project_page.verdict_question("ci", 30) == "A live verdict on ci asks the router's model about each of the 30 triggers you labelled, three times each: about 90 model calls. Run it?"
/// ```
pub fn verdict_question(rule: String, labelled: Int) -> String {
  "A live verdict on "
  <> rule
  <> " asks the router's model about each of the "
  <> int.to_string(labelled)
  <> " triggers you labelled, three times each: about "
  <> int.to_string(labelled * calls_per_label)
  <> " model calls. Run it?"
}

/// A request for a live verdict was pressed: the page waits for the person to
/// confirm it, and sends nothing.
///
/// ## Examples
///
/// ```gleam
/// assert project_page.verdict_asked(project_page.open("p1", 1), "ci").confirming == Some("ci")
/// ```
pub fn verdict_asked(page: Page, rule: String) -> Page {
  Page(
    ..page,
    confirming: Some(rule),
    notice: None,
    rule_note: without_note_of(page.rule_note, Some(rule)),
  )
}

/// The refusal a page keeps for a rule, less the one for `rule` when the person
/// acts on that rule. A refusal of another rule stays where it is.
fn without_note_of(
  held: Option(#(String, Note)),
  rule: Option(String),
) -> Option(#(String, Note)) {
  case held, rule {
    Some(#(named, _)), Some(acted) if named == acted -> None
    Some(_), Some(_) | Some(_), None | None, Some(_) | None, None -> held
  }
}

/// The rule a governance request is about, when it is about one. A label names a
/// trigger and not a rule.
fn rule_of(request: projects.Governance) -> Option(String) {
  case request {
    projects.SetMode(rule:, mode: _)
    | projects.ReadLabels(rule:)
    | projects.Verdict(rule:) -> Some(rule)
    projects.Label(trigger: _, judgement: _)
    | projects.SettleReply(key: _, ruling: _)
    | projects.SettleProposal(id: _, ruling: _)
    | projects.DropNote(id: _)
    | projects.DropReminder(id: _)
    | projects.ReadRoutine(id: _)
    | projects.SettleRoutine(id: _, ruling: _)
    | projects.DropRoutine(id: _) -> None
  }
}

/// The confirmation was declined.
pub fn verdict_kept(page: Page) -> Page {
  Page(..page, confirming: None)
}

/// A governance request is with the daemon. The page asks nothing more of it
/// until it answers.
pub fn governing(page: Page, request: projects.Governance) -> Page {
  Page(
    ..page,
    composing: Sending,
    notice: None,
    confirming: None,
    rule_note: without_note_of(page.rule_note, rule_of(request)),
  )
}

/// The daemon's word on a governance request. A refusal is said in the daemon's
/// own sentence, which is how a refusal of `auto` says what is missing. A read of
/// the triggers that want a label is kept if it decodes, and a label removes its
/// trigger from the list the page holds, so the person sees the list shrink.
///
/// ## Examples
///
/// ```gleam
/// // project_page.governed(page, projects.SetMode("ci", "auto"), answer)
/// ```
pub fn governed(
  page: Page,
  request: projects.Governance,
  answer: projects.Governed,
) -> Page {
  let settled = Page(..page, composing: Ready)

  // A refusal is said as it came; an answer is read by the request it answers.
  case answer {
    projects.GovernDeclined(code: _, words:) ->
      case rule_of(request) {
        Some(rule) -> Page(..settled, rule_note: Some(#(rule, Refusal(words))))
        None -> Page(..settled, notice: Some(Refusal(words)))
      }
    projects.Governed(body:) ->
      case request {
        projects.SetMode(rule:, mode:) ->
          Page(
            ..settled,
            notice: Some(Told(rule <> " is now in " <> mode <> " mode.")),
          )
        projects.ReadLabels(rule: _) -> labels_heard(settled, body)
        projects.Label(trigger:, judgement: _) ->
          Page(
            ..settled,
            labels: option.map(settled.labels, labelled_one(_, trigger)),
            notice: Some(Told("Labelled.")),
          )
        projects.SettleReply(key: _, ruling:) ->
          Page(..settled, notice: Some(Told(project_held.ruled_words(ruling))))
        projects.SettleProposal(id: _, ruling:) ->
          Page(
            ..settled,
            notice: Some(Told(project_notebook.ruled_words(ruling))),
          )
        projects.DropNote(id: _) ->
          Page(..settled, notice: Some(Told("The note is dropped.")))
        projects.DropReminder(id: _) ->
          Page(..settled, notice: Some(Told("The reminder is cancelled.")))
        projects.ReadRoutine(id: _) -> routine_heard(settled, body)

        // The program is put away with the answer, since the question it was
        // opened for is settled.
        projects.SettleRoutine(id: _, ruling:) ->
          Page(
            ..settled,
            routine: None,
            notice: Some(Told(project_routine.ruled_words(ruling))),
          )
        projects.DropRoutine(id: _) ->
          Page(
            ..settled,
            routine: None,
            notice: Some(Told("The routine is removed.")),
          )
        projects.Verdict(rule:) ->
          Page(
            ..settled,
            notice: Some(
              Told(board.verdict_reply_words(board.Live, rule, body)),
            ),
          )
      }
  }
}

/// A read of one routine. One that comes without its program is not kept, because
/// the page would offer to approve something the person can't see.
fn routine_heard(page: Page, body: JsonValue) -> Page {
  case project_routine.decode(body) {
    Ok(project_routine.Routine(program: Some(_), ..) as read) ->
      Page(..page, routine: Some(read), notice: None)
    Ok(project_routine.Routine(program: None, ..)) | Error(Nil) ->
      Page(
        ..page,
        routine: None,
        notice: Some(Refusal("The routine could not be read.")),
      )
  }
}

/// A read of the triggers that want a label. A body that does not decode is said
/// in words and keeps the list the page held.
fn labels_heard(page: Page, body: JsonValue) -> Page {
  case board.decode_labels(body) {
    Ok(read) -> Page(..page, labels: Some(read), notice: None)
    Error(_) ->
      Page(
        ..page,
        notice: Some(Refusal("The triggers to label could not be read.")),
      )
  }
}

/// Whether a preset is to be on.
pub type Switch {
  /// Turn it on.
  Switched

  /// Turn it off.
  Unswitched
}

/// What a person asks of the project's GitHub source from the page.
pub type Source {
  /// Read the project's repository. The source stays off until this is sent.
  SourceOn

  /// Read nothing from GitHub.
  SourceOff

  /// Turn one preset's rule on or off. A rule a preset makes starts in
  /// `observe`, which the daemon decides.
  PresetTurned(
    /// The preset's word.
    id: String,
    /// On or off.
    switch: Switch,
  )

  /// Say what happens to a reply to somebody on the allow list. It goes out by
  /// itself when switched on, and waits for the owner otherwise.
  RepliesUnread(switch: Switch)

  /// Set whose comments may start or steer work, as typed: logins separated by
  /// spaces or commas. A blank box gives the key back to the default, the login
  /// the owner's `gh` is signed in as, which the poller skips as the agent's own,
  /// so a blank list admits no person's comments.
  AllowSet(
    /// The text of the box.
    text: String,
  )
}

/// The write a source control asks for: the keys it changes and no URL, since
/// nothing here turns publishing on. The daemon judges every value with the
/// file's own rules, so a login it refuses is refused in its words.
///
/// ## Examples
///
/// ```gleam
/// // project_page.source_changes(settings, project_page.SourceOn)
/// ```
pub fn source_changes(
  settings: Settings,
  change: Source,
) -> #(List(#(String, Option(List(String)))), Option(String)) {
  // Each control is one key of the one settings write.
  case change {
    SourceOn -> #([#("github", Some(["on"]))], None)
    SourceOff -> #([#("github", Some(["off"]))], None)
    RepliesUnread(switch: Switched) -> #(
      [#("github_replies", Some(["allowed"]))],
      None,
    )
    RepliesUnread(switch: Unswitched) -> #(
      [#("github_replies", Some(["held"]))],
      None,
    )
    PresetTurned(id:, switch:) -> {
      let held = value_of(settings, "presets")

      // A preset is added once and removed alone, and the rest stay as held.
      let next = case switch {
        Switched -> list.unique([id, ..held])
        Unswitched -> list.filter(held, fn(each) { each != id })
      }

      #([#("presets", Some(next))], None)
    }
    AllowSet(text:) ->
      case logins(text) {
        [] -> #([#("github_allow", None)], None)
        listed -> #([#("github_allow", Some(listed))], None)
      }
  }
}

/// The words of a key in force, or none.
pub fn value_of(settings: Settings, key: String) -> List(String) {
  case list.find(settings.settings, fn(each) { each.key == key }) {
    Ok(found) -> found.value
    Error(Nil) -> []
  }
}

/// The logins in a box: words separated by spaces or commas.
fn logins(text: String) -> List(String) {
  string.replace(text, ",", " ")
  |> string.split(" ")
  |> list.filter(fn(word) { word != "" })
}

/// The daemon's word on a settings write. A stored write replaces the settings
/// the page holds, a stale one is read again by the home, and a refusal is said
/// in the daemon's words.
///
/// ## Examples
///
/// ```gleam
/// // project_page.settings_settled(page, projects.SettingsDeclined("bad_request", "no"))
/// ```
pub fn settings_settled(page: Page, write: projects.SettingsWrite) -> Page {
  case write {
    projects.SettingsStored(body:) ->
      case project_settings_view.decode_settings(body) {
        Ok(settings) ->
          Page(
            ..page,
            settings: Held(settings),
            composing: Ready,
            notice: Some(Told("Settings saved.")),
          )
        Error(_) ->
          Page(
            ..page,
            composing: Ready,
            notice: Some(Told(
              "Settings saved. The reply could not be read, so the form shows what it held before.",
            )),
          )
      }
    projects.SettingsDeclined(code: _, words:) ->
      Page(..page, composing: Ready, notice: Some(Refusal(words)))
  }
}

/// The composer's text. An empty request asks nothing, a request past the box's
/// limit is refused in words, and a page already sending asks nothing. The
/// result is the page that waits for the daemon and the request id to send, or
/// the page unchanged.
///
/// ## Examples
///
/// ```gleam
/// assert project_page.posting(project_page.open("p1", 1000), "  ") == Error(project_page.open("p1", 1000))
/// ```
pub fn posting(page: Page, text: String) -> Result(#(Page, String), Page) {
  case page.composing, string.trim(text) {
    Sending, _ -> Error(page)
    Ready, "" -> Error(page)
    Ready, trimmed ->
      case string.byte_size(trimmed) > request_limit {
        True ->
          Error(
            Page(
              ..page,
              request_note: Some(Refusal(
                "That request is longer than the page sends.",
              )),
            ),
          )
        False ->
          Ok(#(Page(..page, composing: Sending, request_note: None), trimmed))
      }
  }
}

/// The daemon's word on a post. A recorded request leaves an empty box, because
/// the page counts it, and a refusal keeps the text.
///
/// ## Examples
///
/// ```gleam
/// // project_page.post_settled(page, projects.Posted("tr-1"))
/// ```
pub fn post_settled(page: Page, posted: projects.Posted) -> Page {
  case posted {
    projects.Posted(_) | projects.Reposted(_) ->
      Page(
        ..page,
        composing: Ready,
        sent: page.sent + 1,
        request_note: Some(Told("Request sent to the router.")),
      )
    projects.NotPosted(code:) ->
      Page(
        ..page,
        composing: Ready,
        request_note: Some(Refusal(post_refusal(code))),
      )
  }
}

/// A refusal of a post, in words. The daemon's code is the only thing that
/// selects them.
///
/// ## Examples
///
/// ```gleam
/// assert project_page.post_refusal("not_found") == "That project is gone."
/// ```
pub fn post_refusal(code: String) -> String {
  case code {
    "not_found" -> "That project is gone."
    "forbidden" -> "Only the owner can post a request."
    _ -> "The daemon did not take that request."
  }
}

/// The request id of the next post: the project, the moment this visit opened,
/// and how many the page has sent. A repeat of one id is `Reposted` and changes
/// nothing, so the daemon dedupes a press that arrives twice. The visit's moment
/// keeps a later visit, which counts from zero again, from repeating an id the
/// daemon already holds and so losing its request.
///
/// ## Examples
///
/// ```gleam
/// assert project_page.request_id(project_page.open("p1", 1000)) == "web-p1-1000-0"
/// ```
pub fn request_id(page: Page) -> String {
  "web-"
  <> page.project
  <> "-"
  <> int.to_string(page.opened)
  <> "-"
  <> int.to_string(page.sent)
}

/// The open label list after one of its triggers was labelled. The count moves
/// only when the trigger was one of this list's candidates: a row labelled from
/// another rule's "would have done" list belongs to that rule, and its count is
/// read again with that rule's labels.
fn labelled_one(held: board.Labels, trigger: String) -> board.Labels {
  let #(taken, left) =
    list.partition(held.candidates, fn(each) { each.trigger == trigger })

  // An empty `taken` is a label for another rule: nothing here moves.
  case taken {
    [] -> held
    [_, ..] ->
      board.Labels(..held, labelled: held.labelled + 1, candidates: left)
  }
}
