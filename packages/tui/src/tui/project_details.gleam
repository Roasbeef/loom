//// A project's own page in the project screen: its name, description,
//// instructions and routing note, the sessions a person put in it, and putting it
//// away (protocol-change/138).
////
//// The page is one list. The texts come first and the sessions after them, and
//// Enter acts on the highlighted row: it edits a text and opens a session. The
//// state is pure, `update` answers what the screen should do, and `rows` draws it.
////
//// Three rules keep a person's writing safe.
////
//// - A text being edited stays in the editor until the daemon has taken it. A
////   refusal, a lost connection and a change made somewhere else all leave it
////   there.
//// - A write names the revision that was read. After a conflict the record is
////   read again, so a second save is a decision to replace the other change, and
////   the notice says so.
//// - Escape leaves an edited text only when it is pressed twice.
////
//// Taking a session out of a project and archiving a project both can be undone.
//// Archiving still asks first, because it stops the router.
////
//// ## Flow
////
//// `new` → `asked` → `observed` → `update` → `changed`, `added`, `removed` or
//// `refused` → `rows`

import etui/keys
import etui/widgets/textarea
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import session_view/project_board
import session_view/project_place.{type Field, type Place} as place
import session_view/text_hygiene
import tui/project_editor
import tui/project_rows.{type Row}
import tui/theme

/// A session of the catalogue, as this page lists it.
pub type Known {
  Known(
    /// The session's id.
    session: String,
    /// What the session is called.
    title: String,
    /// The project it is in, if it is in one.
    project: Option(String),
    /// When it was made, in Unix milliseconds.
    created_ms: Int,
  )
}

/// Where the read of the record stands.
pub type Read {
  /// The shell should read it.
  Due

  /// The shell is reading it.
  Reading

  /// It was read, or the read failed and waits for the person to ask again.
  Settled
}

/// Whether Escape was already pressed on an edited text.
pub type Leaving {
  /// It was not.
  Staying

  /// It was, and the next one drops the text.
  Warned
}

/// Which revision the save of an edited text names.
pub type Base {
  /// The one the text was read at. A read that lands while the editor is open
  /// shows someone else's change, and the save has to meet it as a conflict.
  ReadAt(revision: Int)

  /// Whichever one the page shows. The daemon refused a save, the person was
  /// told, and the next save replaces what is there.
  Newest
}

/// What the person is doing on the page.
pub type Mode {
  /// Moving through the list.
  Browsing

  /// Writing one of the texts.
  Editing(
    /// Which one.
    field: Field,
    /// The text so far, with its cursor.
    input: textarea.TextAreaState,
    /// The revision its save names.
    base: Base,
    /// Whether Escape was pressed.
    leaving: Leaving,
  )

  /// Picking a session to add.
  Choosing(
    /// The highlighted row of `candidates`.
    selected: Int,
  )

  /// Asked whether to put the project away.
  Archiving
}

/// The page.
pub type State {
  State(
    /// The record as last read; none until the first read answers.
    place: Option(Place),
    /// The sessions of the catalogue, newest first.
    known: List(Known),
    /// The session the terminal is attached to.
    attached: String,
    /// Where the read stands.
    read: Read,
    /// The highlighted row of the list.
    selected: Int,
    /// What the person is doing.
    mode: Mode,
  )
}

/// What the screen should do after a key.
pub type Action {
  /// Keep the page with this state.
  Continue(state: State)

  /// Keep the page and say something.
  Say(state: State, words: String)

  /// Leave the page.
  Leave

  /// Write one of the texts over the revision that was read.
  Save(state: State, field: Field, text: String, revision: Int)

  /// Put a session in the project.
  Add(state: State, session: String)

  /// Take a session out of the project.
  Remove(state: State, session: String)

  /// Put the project away.
  Archive(state: State)

  /// Bring the project back.
  Restore(state: State)

  /// Show a session.
  OpenSession(session: String)

  /// Start a session that is in the project from its first prompt.
  NewSession(state: State)
}

/// A row of the list.
type Item {
  /// One of the texts.
  Text(field: Field)

  /// A session of the project.
  Session(member: place.Member)
}

/// The page before anything was read.
///
/// ## Examples
///
/// ```gleam
/// assert project_details.new().read == project_details.Due
/// ```
pub fn new() -> State {
  State(
    place: None,
    known: [],
    attached: "",
    read: Due,
    selected: 0,
    mode: Browsing,
  )
}

/// Marks the record to be read again.
///
/// ## Examples
///
/// ```gleam
/// // project_details.due(state)
/// ```
pub fn due(state: State) -> State {
  State(..state, read: Due)
}

/// Records that the shell started the read, so that it starts one and not one a
/// tick.
///
/// ## Examples
///
/// ```gleam
/// let state = project_details.asked(project_details.new())
/// assert state.read == project_details.Reading
/// ```
pub fn asked(state: State) -> State {
  State(..state, read: Reading)
}

/// Files a read. The highlight stays inside the list, and a text being edited
/// stays as it is, with the revision its save names.
///
/// ## Examples
///
/// ```gleam
/// // project_details.observed(state, place, known, session)
/// ```
pub fn observed(
  state: State,
  fresh: Place,
  known: List(Known),
  attached: String,
) -> State {
  State(..state, place: Some(fresh), known:, attached:, read: Settled)
  |> clamped
}

/// Files a job that did not complete. A read is not asked for again until the
/// person asks, and nothing the person wrote is touched.
///
/// ## Examples
///
/// ```gleam
/// // project_details.failed(state)
/// ```
pub fn failed(state: State) -> State {
  case state.read {
    Reading -> State(..state, read: Settled)
    Due | Settled -> state
  }
}

/// Files the record that the daemon answered archiving or restoring with. The
/// change is over, so the page goes back to its list. A text that was opened
/// while the change ran stays open.
///
/// ## Examples
///
/// ```gleam
/// // project_details.changed(state, place)
/// ```
pub fn changed(state: State, fresh: Place) -> State {
  State(..state, place: Some(fresh), mode: over(state.mode)) |> clamped
}

/// Files the record that the daemon answered a save of `text` with. The editor
/// closes if that is still the text it holds. What was typed since the save
/// stays, over the revision the save made.
///
/// ## Examples
///
/// ```gleam
/// // project_details.saved(state, place, project_place.Name, "loom")
/// ```
pub fn saved(state: State, fresh: Place, field: Field, text: String) -> State {
  // The page can show another text's editor by the time a save is answered.
  let mode = case state.mode {
    Editing(field: open, input:, base:, leaving:) ->
      // Only an editor that holds exactly what was saved has nothing left to do.
      case open == field && textarea.value(input) == text {
        True -> Browsing
        False ->
          Editing(field: open, input:, leaving:, base: followed(base, fresh))
      }

    Browsing | Choosing(..) | Archiving -> Browsing
  }

  State(..state, place: Some(fresh), mode:) |> clamped
}

/// The base of an open text after this page's own save. The save was accepted
/// over the revision before `fresh`, so a text read at that one has met every
/// change but the save itself. An older base still has a conflict to meet.
fn followed(base: Base, fresh: Place) -> Base {
  case base {
    ReadAt(revision:) if revision == fresh.revision - 1 -> ReadAt(fresh.revision)
    ReadAt(..) -> base
    Newest -> ReadAt(fresh.revision)
  }
}

/// The mode after a change was accepted. A choice or a question has its answer,
/// and a text being edited is the person's and stays.
fn over(mode: Mode) -> Mode {
  case mode {
    Editing(..) -> mode
    Browsing | Choosing(..) | Archiving -> Browsing
  }
}

/// Files a session that was put in the project. The reply names only the two ids,
/// so the row is added here and the record is read again behind it. The time of
/// adding is the daemon's, and shows as unknown until that read.
///
/// ## Examples
///
/// ```gleam
/// // project_details.added(state, "s-1")
/// ```
pub fn added(state: State, session: String) -> State {
  with_members(state, 1, fn(members) {
    [place.Member(session:, added_ms: None), ..members]
  })
}

/// Files a session that was taken out of the project, and reads the record again
/// behind it.
///
/// ## Examples
///
/// ```gleam
/// // project_details.removed(state, "s-1")
/// ```
pub fn removed(state: State, session: String) -> State {
  with_members(state, -1, fn(members) {
    list.filter(members, fn(member) { member.session != session })
  })
}

/// The page with other members, `more` of them than before, and its record due.
fn with_members(
  state: State,
  more: Int,
  change: fn(List(place.Member)) -> List(place.Member),
) -> State {
  let place =
    option.map(state.place, fn(shown) {
      place.Place(
        ..shown,
        members: change(shown.members),
        member_count: int.max(0, shown.member_count + more),
      )
    })

  State(..state, place:, mode: over(state.mode), read: Due) |> clamped
}

/// Files a refusal. A text stays in the editor. After a conflict the record is
/// read again, and the next save names the revision that read brings.
///
/// ## Examples
///
/// ```gleam
/// // project_details.refused(state, "conflict")
/// ```
pub fn refused(state: State, code: String) -> State {
  // The question whether to archive has its answer. A text or a choice is kept,
  // and the person is told that the next save replaces someone else's text.
  let mode = case state.mode, code {
    Archiving, _ -> Browsing
    Editing(field:, input:, leaving:, ..), "conflict" ->
      Editing(field:, input:, leaving:, base: Newest)
    Browsing, _ | Editing(..), _ | Choosing(..), _ -> state.mode
  }

  // What was shown is out of date, so it is read again.
  let read = case code {
    "conflict" | "not_found" -> Due
    _ -> state.read
  }

  State(..state, mode:, read:)
}

/// What a refusal says. A conflict met while editing also says what the next save
/// does, because it replaces what someone else wrote.
///
/// ## Examples
///
/// ```gleam
/// // project_details.refusal_words(state, "conflict", "")
/// ```
pub fn refusal_words(state: State, code: String, message: String) -> String {
  let words = place.refusal_words(code, message)

  // Only a conflict met in the editor puts something the person wrote at stake.
  case code, state.mode {
    "conflict", Editing(..) ->
      words
      <> " Your text is still here. Ctrl+S replaces what is there now, and Esc "
      <> "twice shows it."
    _, _ -> words
  }
}

/// Whether the project shown is archived, which has no board to go back to.
///
/// ## Examples
///
/// ```gleam
/// assert project_details.standing(project_details.new()) == place.Active
/// ```
pub fn standing(state: State) -> place.Standing {
  case state.place {
    Some(shown) -> shown.standing
    None -> place.Active
  }
}

// --- keys --------------------------------------------------------------------

/// Handles one key.
///
/// ## Examples
///
/// ```gleam
/// assert project_details.update(keys.Escape, project_details.new())
///   == project_details.Leave
/// ```
pub fn update(key: keys.Key, state: State) -> Action {
  // Until the record is read there is nothing to act on but the way out.
  case state.place, state.mode {
    None, _ ->
      case key {
        keys.Escape -> Leave
        keys.Char("r") -> Continue(due(state))
        _ -> Continue(state)
      }
    Some(shown), Browsing -> browsing(key, state, shown)
    Some(shown), Editing(field:, input:, base:, leaving:) ->
      editing(key, state, shown, field, input, base, leaving)
    Some(shown), Choosing(selected:) -> choosing(key, state, shown, selected)
    Some(_), Archiving -> archiving(key, state)
  }
}

/// Handles pasted text, which has a place to go only while a text is edited.
///
/// ## Examples
///
/// ```gleam
/// let state = project_details.new()
/// assert project_details.update_pasted("x", state)
///   == project_details.Continue(state)
/// ```
pub fn update_pasted(pasted: String, state: State) -> Action {
  // The list and the question have no text for a paste to go into.
  case state.mode {
    Editing(field:, input:, base:, ..) -> {
      // A name is one line, and every other text keeps the lines of the paste.
      let words = case field {
        place.Name -> text_hygiene.single_line(pasted)
        place.Description | place.Instructions | place.RoutingNote -> pasted
      }

      written(state, field, base, project_editor.pasted(input, words))
    }
    Browsing | Choosing(..) | Archiving -> Continue(state)
  }
}

/// Keys on the list.
fn browsing(key: keys.Key, state: State, shown: Place) -> Action {
  let last = list.length(items(shown)) - 1

  // Enter, `x`, `+` and `n` need a project in a state to take them, and each
  // says so when it is not.
  case key, shown.standing {
    keys.Escape, _ -> Leave
    keys.Up, _ ->
      Continue(State(..state, selected: int.max(0, state.selected - 1)))
    keys.Down, _ ->
      Continue(State(..state, selected: int.min(last, state.selected + 1)))
    keys.Home, _ -> Continue(State(..state, selected: 0))
    keys.End, _ -> Continue(State(..state, selected: last))
    keys.Char("r"), _ -> Continue(due(state))
    keys.Enter, _ -> activated(state, shown)
    keys.Char("x"), _ -> removing(state, shown)
    keys.Char("R"), place.Archived -> Restore(state)
    keys.Char("R"), place.Active -> Say(state, "This project is not archived.")
    keys.Char("+"), place.Active ->
      Continue(State(..state, mode: Choosing(selected: 0)))
    keys.Char("n"), place.Active -> NewSession(state)
    keys.Char("A"), place.Active -> Continue(State(..state, mode: Archiving))
    keys.Char("+"), place.Archived
    | keys.Char("n"), place.Archived
    | keys.Char("A"), place.Archived
    -> Say(state, "This project is archived. R restores it.")
    _, _ -> Continue(state)
  }
}

/// Enter on the highlighted row.
fn activated(state: State, shown: Place) -> Action {
  case highlighted(state, shown) {
    Ok(Text(field)) ->
      written(
        state,
        field,
        ReadAt(shown.revision),
        textarea.state_from_string(place.text_of(shown, field)),
      )
    Ok(Session(member)) -> OpenSession(member.session)
    Error(Nil) -> Continue(state)
  }
}

/// `x` on the highlighted row, which only a session answers to.
fn removing(state: State, shown: Place) -> Action {
  case highlighted(state, shown) {
    Ok(Session(member)) -> Remove(state, member.session)
    Ok(Text(_)) -> Say(state, "Select a session to take it out.")
    Error(Nil) -> Continue(state)
  }
}

/// Keys while a text is edited. Enter ends a name and breaks a line in every
/// other text, and Ctrl+S saves any of them.
fn editing(
  key: keys.Key,
  state: State,
  shown: Place,
  field: Field,
  input: textarea.TextAreaState,
  base: Base,
  leaving: Leaving,
) -> Action {
  case key, field {
    keys.Ctrl("s"), _ | keys.Enter, place.Name ->
      saving(state, shown, field, base, textarea.value(input))
    keys.Enter, _ -> written(state, field, base, project_editor.broken(input))
    keys.Escape, _ -> escaping(state, shown, field, input, base, leaving)
    _, _ -> written(state, field, base, project_editor.typed(key, input))
  }
}

/// The page with the editor holding `input`.
fn written(
  state: State,
  field: Field,
  base: Base,
  input: textarea.TextAreaState,
) -> Action {
  Continue(
    State(..state, mode: Editing(field:, input:, base:, leaving: Staying)),
  )
}

/// Sends a text the daemon would take. An unchanged one closes the editor and
/// writes nothing.
fn saving(
  state: State,
  shown: Place,
  field: Field,
  base: Base,
  text: String,
) -> Action {
  let same = text == place.text_of(shown, field)

  // Only a person who was told of a conflict writes over what the page shows.
  let revision = case base {
    ReadAt(revision:) -> revision
    Newest -> shown.revision
  }

  // A text the daemon would refuse is not sent, and neither is one it has.
  case place.acceptable(field, text), same {
    Error(words), _ -> Say(state, words)
    Ok(Nil), True -> Continue(State(..state, mode: Browsing))
    Ok(Nil), False -> Save(state, field, text, revision)
  }
}

/// Escape in the editor. An edited text takes two.
fn escaping(
  state: State,
  shown: Place,
  field: Field,
  input: textarea.TextAreaState,
  base: Base,
  leaving: Leaving,
) -> Action {
  let same = textarea.value(input) == place.text_of(shown, field)

  // There is nothing to lose when the text is the one the daemon has.
  case same, leaving {
    True, _ | False, Warned -> Continue(State(..state, mode: Browsing))
    False, Staying ->
      Say(
        State(..state, mode: Editing(field:, input:, base:, leaving: Warned)),
        "Not saved. Esc again drops your changes, and Ctrl+S saves them.",
      )
  }
}

/// Keys while a session is picked.
fn choosing(
  key: keys.Key,
  state: State,
  shown: Place,
  selected: Int,
) -> Action {
  let rows = candidates(state, shown)
  let last = int.max(0, list.length(rows) - 1)
  let at = fn(index) {
    Continue(State(..state, mode: Choosing(selected: index)))
  }

  // Only Enter asks the daemon for anything.
  case key {
    keys.Escape -> Continue(State(..state, mode: Browsing))
    keys.Up -> at(int.max(0, selected - 1))
    keys.Down -> at(int.min(last, selected + 1))
    keys.Home -> at(0)
    keys.End -> at(last)
    keys.Enter ->
      case list.first(list.drop(rows, selected)) {
        Ok(found) -> Add(state, found.session)
        Error(Nil) -> Continue(state)
      }
    _ -> Continue(state)
  }
}

/// Keys on the question whether to archive. Only Enter does, so a stray key
/// can't.
fn archiving(key: keys.Key, state: State) -> Action {
  case key {
    keys.Enter -> Archive(state)
    keys.Escape -> Continue(State(..state, mode: Browsing))
    _ -> Continue(state)
  }
}

// --- the lists ---------------------------------------------------------------

/// The rows a person moves through: the texts, then the sessions.
fn items(shown: Place) -> List(Item) {
  list.append(
    list.map(place.editable(shown), Text),
    list.map(shown.members, Session),
  )
}

fn highlighted(state: State, shown: Place) -> Result(Item, Nil) {
  list.first(list.drop(items(shown), state.selected))
}

/// Keeps the highlight on a row that exists.
fn clamped(state: State) -> State {
  // Before the first read there are no rows, and the highlight waits at the top.
  let last = case state.place {
    Some(shown) -> int.max(0, list.length(items(shown)) - 1)
    None -> 0
  }

  State(..state, selected: int.min(state.selected, last))
}

/// The sessions that could be added: every known one that is not in this project,
/// with the one the terminal is attached to first.
///
/// ## Examples
///
/// ```gleam
/// // project_details.candidates(state, place)
/// ```
pub fn candidates(state: State, shown: Place) -> List(Known) {
  let #(attached, rest) =
    list.filter(state.known, fn(each) {
      each.project != Some(shown.id)
      && !list.any(shown.members, fn(member) { member.session == each.session })
    })
    |> list.partition(fn(each) { each.session == state.attached })

  list.append(attached, rest)
}

// --- drawing -----------------------------------------------------------------

/// The page's rows.
///
/// ## Examples
///
/// ```gleam
/// // project_details.rows(state, 80, now_ms)
/// ```
pub fn rows(state: State, width: Int, now_ms: Int) -> List(Row) {
  case state.place, state.mode {
    None, _ -> [
      project_rows.plain(
        case state.read {
          Due | Reading -> "Reading the project..."
          Settled -> "The project could not be read. r tries again."
        },
        theme.overlay_quiet(),
      ),
    ]
    Some(shown), Browsing -> list_rows(state, shown, width, now_ms)
    Some(shown), Editing(field:, input:, ..) ->
      editor_rows(shown, field, input, width)
    Some(shown), Choosing(selected:) ->
      choosing_rows(state, shown, selected, width, now_ms)
    Some(shown), Archiving -> archiving_rows(shown, width)
  }
}

/// The key hints for what the person is doing.
///
/// ## Examples
///
/// ```gleam
/// // project_details.help(state)
/// ```
pub fn help(state: State) -> String {
  case state.mode, standing(state) {
    Browsing, place.Active ->
      "Enter edit or open · + add a session · n new session · x take out · "
      <> "A archive · Esc back"
    Browsing, place.Archived ->
      "R restore · Enter edit or open · x take out · Esc close"
    Editing(field: place.Name, ..), _ -> "Enter save · Esc cancel"
    Editing(..), _ -> "Ctrl+S save · Enter new line · Esc cancel"
    Choosing(..), _ -> "↑/↓ select · Enter add · Esc cancel"
    Archiving, _ -> "Enter archive the project · Esc cancel"
  }
}

/// The list: the project's place, its texts with what the highlighted one is for,
/// and its sessions.
fn list_rows(state: State, shown: Place, width: Int, now_ms: Int) -> List(Row) {
  // The word is first, so that a narrow terminal does not cut it off.
  let heading = case shown.standing {
    place.Active -> shown.workspace
    place.Archived -> "ARCHIVED · " <> shown.workspace
  }

  let fields = place.editable(shown)
  let texts =
    list.index_map(fields, fn(field, index) {
      text_rows(shown, field, index, state.selected, width)
    })

  list.flatten([
    [quiet(heading, width), blank()],
    list.flatten(texts),
    [blank(), quiet(count_words(shown), width)],
    member_rows(state, shown, list.length(fields), width, now_ms),
  ])
}

/// One text as a row, with who reads it below the highlighted one.
fn text_rows(
  shown: Place,
  field: Field,
  index: Int,
  selected: Int,
  width: Int,
) -> List(Row) {
  let mark = project_rows.marked(index, selected)
  let text = place.text_of(shown, field)
  let row =
    project_rows.choice(
      string.pad_end(place.label(field), 14, " ") <> preview(text),
      extent(text),
      mark,
      width,
    )

  // Who reads a text matters when it is about to be edited, so it is said for
  // the highlighted one alone.
  case mark {
    project_rows.Unmarked -> [row]
    project_rows.Marked -> [
      row,
      ..project_rows.indented(
        place.reader_words(field, shown.decision_service),
        theme.overlay_quiet(),
        4,
        width,
      )
    ]
  }
}

/// The first line of a text that says something.
fn preview(text: String) -> String {
  string.split(text, "\n")
  |> list.map(text_hygiene.single_line)
  |> list.find(fn(line) { string.trim(line) != "" })
  |> option.from_result
  |> option.unwrap("none")
}

/// How much more there is than the preview shows.
fn extent(text: String) -> String {
  case list.length(string.split(string.trim(text), "\n")) {
    0 | 1 -> ""
    lines -> int.to_string(lines) <> " lines"
  }
}

/// The heading of the sessions. The record lists only the newest of a long list,
/// and then the heading says so.
fn count_words(shown: Place) -> String {
  let listed = list.length(shown.members)

  // The three cases are none, more than are listed, and all of them.
  case shown.member_count {
    0 -> "NO SESSIONS YET"
    count if count > listed ->
      "SESSIONS ("
      <> int.to_string(listed)
      <> " newest of "
      <> int.to_string(count)
      <> ")"
    count -> "SESSIONS (" <> int.to_string(count) <> ")"
  }
}

/// The sessions as rows, each with how long ago it was added.
fn member_rows(
  state: State,
  shown: Place,
  offset: Int,
  width: Int,
  now_ms: Int,
) -> List(Row) {
  list.index_map(shown.members, fn(member, index) {
    project_rows.choice(
      title_of(state, member.session),
      project_board.age_words(member.added_ms, now_ms),
      project_rows.marked(offset + index, state.selected),
      width,
    )
  })
}

/// What a session is called. One that the catalogue's list does not have, such as
/// an archived one, is shown by its id.
fn title_of(state: State, session: String) -> String {
  let title =
    list.find(state.known, fn(each) { each.session == session })
    |> option.from_result
    |> option.map(fn(found) { found.title })
    |> option.lazy_unwrap(fn() { text_hygiene.single_line(session) })

  attached_words(state, session, title)
}

fn attached_words(state: State, session: String, title: String) -> String {
  case session == state.attached {
    True -> title <> " (open here)"
    False -> title
  }
}

/// The editor. The text is drawn with its cursor, and the count of its bytes
/// shows what is left before the daemon would refuse it.
fn editor_rows(
  shown: Place,
  field: Field,
  input: textarea.TextAreaState,
  width: Int,
) -> List(Row) {
  let size = string.byte_size(textarea.value(input))
  let count =
    string.uppercase(place.label(field))
    <> " · "
    <> int.to_string(size)
    <> " of "
    <> int.to_string(place.limit(field))
    <> " bytes"

  list.flatten([
    [project_rows.plain(count, theme.overlay_signal())],
    project_rows.wrapped(
      place.reader_words(field, shown.decision_service),
      theme.overlay_quiet(),
      width,
    ),
    [blank()],
    project_editor.rows(input, width),
  ])
}

/// The sessions that could be added. A session is in one project at most, so one
/// that has a project says that adding it takes it out of there.
fn choosing_rows(
  state: State,
  shown: Place,
  selected: Int,
  width: Int,
  now_ms: Int,
) -> List(Row) {
  let found = candidates(state, shown)

  // An empty list says why it is empty.
  let note = case found {
    [] -> "Every session is already in this project."
    _ ->
      "A session that has already started keeps the instructions it started "
      <> "with."
  }

  let listed =
    list.index_map(found, fn(each, index) {
      let title = attached_words(state, each.session, each.title)

      // Moving a session out of another project is said before it is done.
      let title = case each.project {
        Some(_) -> title <> " · moves from another project"
        None -> title
      }

      project_rows.choice(
        title,
        project_board.age_words(Some(each.created_ms), now_ms),
        project_rows.marked(index, selected),
        width,
      )
    })

  list.flatten([
    [project_rows.plain("ADD A SESSION", theme.overlay_signal())],
    project_rows.wrapped(note, theme.overlay_quiet(), width),
    [blank()],
    listed,
  ])
}

/// The question whether to put the project away, and what that does to its
/// router and its sessions.
fn archiving_rows(shown: Place, width: Int) -> List(Row) {
  project_rows.wrapped(
    "Archive " <> text_hygiene.single_line(shown.name) <> "?",
    theme.overlay_signal(),
    width,
  )
  |> list.append(project_rows.wrapped(
    "Its router stops and it takes no more messages. Its sessions stay as they "
      <> "are, and you can restore it later. It can't be archived while a ticket "
      <> "is being worked.",
    theme.overlay_plain(),
    width,
  ))
}

/// One quiet line, made safe to draw and cut to the width.
fn quiet(words: String, width: Int) -> Row {
  project_rows.fitted(
    text_hygiene.single_line(words),
    theme.overlay_quiet(),
    width,
  )
}

fn blank() -> Row {
  project_rows.plain("", theme.overlay_plain())
}
