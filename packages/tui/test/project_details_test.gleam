//// The project's own page (protocol-change/138): editing its texts, its sessions,
//// and putting it away. The cases here are the page's state alone; the shipped
//// loop is in `project_place_test`.

import etui/keys
import etui/widgets/textarea
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import session_view/project_place as place
import tui/project_details as details
import tui/project_rows

fn project() -> place.Place {
  place.Place(
    id: "p1",
    name: "loom",
    description: "",
    instructions: "run make check\nthen push",
    routing_note: None,
    decision_service: place.RouterOnly,
    revision: 4,
    standing: place.Active,
    workspace: "/work",
    members: [place.Member("s-in", Some(1000))],
    member_count: 1,
  )
}

fn known(session: String, project: option.Option(String)) -> details.Known {
  details.Known(session:, title: "title " <> session, project:, created_ms: 0)
}

// The page after its first read, with one member, one session of another project
// and two of none, the second of which the terminal shows.
fn page() -> details.State {
  details.observed(
    details.new(),
    project(),
    [
      known("s-in", Some("p1")),
      known("s-other", Some("p2")),
      known("s-free", None),
      known("s-here", None),
    ],
    "s-here",
  )
}

fn press(state: details.State, keys: List(keys.Key)) -> details.State {
  list.fold(keys, state, fn(state, key) {
    case details.update(key, state) {
      details.Continue(state) | details.Say(state, _) -> state
      _ -> panic as "the key asked for something else"
    }
  })
}

fn text(state: details.State) -> String {
  details.rows(state, 100, 2000)
  |> list.map(fn(row) {
    list.map(row.line.spans, fn(span) { span.content }) |> string.concat
  })
  |> string.join("\n")
}

pub fn the_page_lists_the_texts_and_the_sessions_by_title_test() {
  let shown = text(page())
  assert string.contains(shown, "loom")
  assert string.contains(shown, "run make check")
  assert string.contains(shown, "2 lines")
  assert string.contains(shown, "\n    What the project is called.")
  assert string.contains(shown, "SESSIONS (1)")
  assert string.contains(shown, "title s-in")

  // The daemon did not send a routing note, so there is none to edit.
  assert !string.contains(shown, "Routing note")
}

pub fn a_name_is_edited_and_saved_over_the_revision_that_was_read_test() {
  let state = press(page(), [keys.Enter, keys.Char("s")])
  let assert details.Save(_, place.Name, "looms", 4) =
    details.update(keys.Enter, state)
    as "Enter saves a name"
  let assert details.Save(_, place.Name, "looms", 4) =
    details.update(keys.Ctrl("s"), state)
    as "Ctrl+S saves it too"
}

pub fn enter_breaks_a_line_in_the_instructions_test() {
  let state =
    press(page(), [
      keys.Down,
      keys.Down,
      keys.Enter,
      keys.Enter,
      keys.Char("x"),
    ])
  let assert details.Save(_, place.Instructions, saved, 4) =
    details.update(keys.Ctrl("s"), state)
    as "Ctrl+S saves the instructions"
  assert saved == "run make check\nthen push\nx"
}

pub fn an_unchanged_text_writes_nothing_and_an_empty_name_is_refused_test() {
  let editing = press(page(), [keys.Enter])
  let assert details.Continue(details.State(mode: details.Browsing, ..)) =
    details.update(keys.Enter, editing)
    as "there is nothing to save"

  let assert details.Say(state, "A project needs a name.") =
    details.update(keys.Enter, press(editing, [keys.Ctrl("u")]))
    as "a name can't be cleared"
  let assert details.Editing(..) = state.mode as "the editor stays open"
}

pub fn escape_drops_an_edit_only_the_second_time_test() {
  let edited = press(page(), [keys.Enter, keys.Char("s")])
  let assert details.Say(warned, _) = details.update(keys.Escape, edited)
    as "the first Escape says the text is not saved"
  let assert details.Editing(..) = warned.mode as "the text is still there"
  assert press(warned, [keys.Escape]).mode == details.Browsing

  // Typing again takes the warning back.
  let assert details.Say(_, _) =
    details.update(keys.Escape, press(warned, [keys.Char("!")]))
    as "a new edit is warned about again"
}

pub fn a_conflict_keeps_the_text_and_the_next_save_names_the_new_revision_test() {
  let edited = press(page(), [keys.Enter, keys.Char("s")])
  let refused = details.refused(edited, "conflict")
  assert refused.read == details.Due
  assert string.contains(
    details.refusal_words(edited, "conflict", ""),
    "Your text is still here",
  )

  let fresh = place.Place(..project(), name: "theirs", revision: 5)
  let read = details.observed(refused, fresh, [], "s-here")
  let assert details.Save(_, place.Name, "looms", 5) =
    details.update(keys.Enter, read)
    as "the text is saved over the record as it is now"
}

pub fn the_session_the_terminal_shows_is_offered_first_test() {
  let state = page()
  assert list.map(details.candidates(state, project()), fn(each) {
      each.session
    })
    == ["s-here", "s-other", "s-free"]

  let picking = press(state, [keys.Char("+")])
  assert string.contains(text(picking), "title s-here (open here)")
  assert string.contains(text(picking), "moves from another project")

  let assert details.Add(_, "s-other") =
    details.update(keys.Enter, press(picking, [keys.Down]))
    as "Enter adds the highlighted session"
}

pub fn x_takes_out_a_session_and_not_a_text_test() {
  let assert details.Say(_, _) = details.update(keys.Char("x"), page())
    as "a text is not a session"
  let on_session = press(page(), [keys.End])
  let assert details.Remove(_, "s-in") =
    details.update(keys.Char("x"), on_session)
    as "the highlighted session is taken out"
  let assert details.OpenSession("s-in") =
    details.update(keys.Enter, on_session)
    as "Enter opens it"
}

pub fn archiving_asks_first_and_an_archived_project_offers_a_restore_test() {
  let asked = press(page(), [keys.Char("A")])
  assert string.contains(text(asked), "Archive loom?")
  assert press(asked, [keys.Char("y")]) == asked
  let assert details.Archive(_) = details.update(keys.Enter, asked)
    as "only Enter archives"

  let gone =
    details.changed(asked, place.Place(..project(), standing: place.Archived))
  assert string.contains(text(gone), "ARCHIVED")
  let assert details.Restore(_) = details.update(keys.Char("R"), gone)
    as "R restores"
  let assert details.Say(_, _) = details.update(keys.Char("n"), gone)
    as "an archived project takes no sessions"
}

pub fn a_failed_read_can_be_asked_for_again_test() {
  let lost = details.failed(details.asked(details.new()))
  assert lost.read == details.Settled
  assert string.contains(text(lost), "r tries again")
  assert press(lost, [keys.Char("r")]).read == details.Due
}

pub fn a_pasted_name_is_one_line_and_a_paste_on_the_list_is_nothing_test() {
  let assert details.Continue(state) =
    details.update_pasted("a\nb", press(page(), [keys.Enter]))
    as "the paste goes in the editor"
  let assert details.Editing(input:, ..) = state.mode as "the editor is open"
  assert !string.contains(textarea.value(input), "\n")
  assert details.update_pasted("A", page()) == details.Continue(page())
}

// A name or a title can hold what a stranger wrote.
pub fn a_hostile_title_is_inert_test() {
  let hostile = place.Place(..project(), name: "a\u{1b}[2J\u{202e}b")
  let shown = text(details.observed(page(), hostile, [], ""))
  assert !string.contains(shown, "\u{1b}")
  assert !string.contains(shown, "\u{202e}")
}

pub fn the_highlight_stays_inside_a_list_that_got_shorter_test() {
  let state = press(page(), [keys.End])
  let fewer = place.Place(..project(), members: [], member_count: 0)
  let rows = details.rows(details.observed(state, fewer, [], ""), 80, 0)
  assert list.any(rows, fn(row) { row.mark == project_rows.Marked })
}

// The restore of an archived project can take seconds, and the page is not locked
// while it runs.
pub fn a_text_opened_while_a_change_runs_stays_open_test() {
  let edited = press(page(), [keys.Enter, keys.Char("s")])
  assert details.changed(edited, project()).mode == edited.mode
  assert details.removed(edited, "s-in").mode == edited.mode
  assert details.added(edited, "s-free").mode == edited.mode
}

pub fn a_save_closes_the_editor_unless_more_was_typed_test() {
  let edited = press(page(), [keys.Enter, keys.Char("s")])
  let fresh = place.Place(..project(), name: "looms", revision: 5)
  assert details.saved(edited, fresh, place.Name, "looms").mode
    == details.Browsing

  // What was typed since goes over the save that was just made.
  let more = press(edited, [keys.Char("!")])
  let assert details.Save(_, place.Name, "looms!", 5) =
    details.update(keys.Enter, details.saved(more, fresh, place.Name, "looms"))
    as "the text typed since the save is still there"

  // The save of one text says nothing about another one's editor.
  let other = press(page(), [keys.Down, keys.Enter, keys.Char("d")])
  let assert details.Save(_, place.Description, "d", 5) =
    details.update(
      keys.Ctrl("s"),
      details.saved(other, fresh, place.Name, "looms"),
    )
    as "the other text is still open"
}

// Without a refusal nobody told the person about the other change, so the save
// has to name the revision its text was read at and be refused.
pub fn a_read_that_lands_under_the_editor_does_not_move_its_revision_test() {
  let edited = press(page(), [keys.Enter, keys.Char("s")])
  let theirs = place.Place(..project(), name: "theirs", revision: 5)
  let read = details.observed(edited, theirs, [], "s-here")
  let assert details.Save(_, place.Name, "looms", 4) =
    details.update(keys.Enter, read)
    as "the save meets the other change as a conflict"

  // Neither does a save of ours that was itself made over a newer revision.
  let later = place.Place(..theirs, revision: 6)
  let saved = details.saved(read, later, place.Description, "d")
  let assert details.Save(_, place.Name, "looms", 4) =
    details.update(keys.Enter, saved)
    as "the older text still has a conflict to meet"
}
