//// The rules of a project's page (`web_view/project_page`): which settings a form
//// changes, how publishing names its URL, and how the composer takes a request.

import core/json
import gleam/list
import gleam/option.{None, Some}
import session_view/project_settings_view as settings_view
import web_view/project_page.{Form, Page}
import web_view/projects

fn held() -> settings_view.Settings {
  let assert Ok(decoded) =
    settings_view.decode_settings(
      json.Object([
        #("project", json.String("p1")),
        #("revision", json.Int(4)),
        #("publish_url", json.String("https://github.com/o/n")),
        #(
          "settings",
          json.Array([
            row("check", ["make check"], "project"),
            row("setup", [], "default"),
            row("max_workers", ["4"], "default"),
            row("protected_paths", ["Makefile", ".github/**"], "default"),
            row("workers_on", ["here"], "default"),
          ]),
        ),
      ]),
    )
  decoded
}

fn row(key: String, value: List(String), source: String) -> json.JsonValue {
  json.Object([
    #("key", json.String(key)),
    #("value", json.Array(list_of(value))),
    #("source", json.String(source)),
  ])
}

fn list_of(words: List(String)) -> List(json.JsonValue) {
  case words {
    [] -> []
    [word, ..rest] -> [json.String(word), ..list_of(rest)]
  }
}

// A form that holds what is in force asks for nothing.
pub fn an_unchanged_form_asks_for_nothing_test() {
  assert project_page.changes(
      held(),
      Form("make check", "", "4", "Makefile .github/**", "here"),
    )
    == []
}

// Only a key whose text differs is sent, a new command is its one word, a list is
// its patterns, and a blank box releases a key the project holds and leaves a key
// it does not hold alone.
pub fn only_a_key_that_differs_is_sent_test() {
  assert project_page.changes(
      held(),
      Form("make verify", " make deps ", "6", "docs/** Makefile", "box/loom"),
    )
    == [
      #("check", Some(["make verify"])),
      #("setup", Some(["make deps"])),
      #("max_workers", Some(["6"])),
      #("protected_paths", Some(["docs/**", "Makefile"])),
      #("workers_on", Some(["box/loom"])),
    ]

  assert project_page.changes(
      held(),
      Form("", "", "4", "Makefile .github/**", "here"),
    )
    == [#("check", None)]
}

// Turning publishing on names the URL the settings showed, and turning it off
// names none.
pub fn publishing_on_names_the_url_the_daemon_showed_test() {
  assert project_page.publishing(held(), project_page.PublishOn)
    == #([#("publish", Some(["pull_request"]))], Some("https://github.com/o/n"))
  assert project_page.publishing(held(), project_page.PublishOff)
    == #([#("publish", Some(["off"]))], None)
}

// The composer takes a request once, refuses an empty one and a long one, and
// counts a recorded one so the box empties and the next id differs.
pub fn the_composer_sends_once_and_counts_a_recorded_request_test() {
  let page = project_page.open("p1", 1000)

  assert project_page.posting(page, "  ") == Error(page)
  let assert Error(Page(request_note: Some(project_page.Refusal(_)), ..)) =
    project_page.posting(page, string_of(project_page.request_limit + 1))

  let assert Ok(#(waiting, "fix the flaky test")) =
    project_page.posting(page, " fix the flaky test ")
  assert waiting.composing == project_page.Sending
  assert project_page.posting(waiting, "again") == Error(waiting)

  let recorded = project_page.post_settled(waiting, projects.Posted("tr-1"))
  assert recorded.sent == 1
  assert project_page.request_id(page) == "web-p1-1000-0"
  assert project_page.request_id(recorded) == "web-p1-1000-1"

  let refused =
    project_page.post_settled(waiting, projects.NotPosted("not_found"))
  assert refused.sent == 0
  assert refused.composing == project_page.Ready
}

// The right pane is the page's own choice, and a narrow screen shows it only
// after a link chose it.
pub fn choosing_a_pane_reveals_it_and_back_keeps_the_choice_test() {
  let page = project_page.open("p1", 1)

  assert page.right == project_page.Activity
  assert page.reveal == project_page.ListShown

  let chosen = project_page.choose(page, project_page.Ticket("t-1"))
  assert chosen.right == project_page.Ticket("t-1")
  assert chosen.reveal == project_page.PaneShown

  let back = project_page.list_shown(chosen)
  assert back.right == project_page.Ticket("t-1")
  assert back.reveal == project_page.ListShown
}

// The one publishing button asks for the opposite of the state in force.
pub fn the_publishing_button_asks_for_the_opposite_test() {
  let settings = held()

  // The fixture holds no `publish` key, so publishing is off.
  assert project_page.publishing_change(settings) == project_page.PublishOn

  let assert Ok(on) =
    settings_view.decode_settings(
      json.Object([
        #("project", json.String("p1")),
        #("revision", json.Int(4)),
        #("settings", json.Array([row("publish", ["pull_request"], "project")])),
      ]),
    )
  assert project_page.publishing_change(on) == project_page.PublishOff
}

// A refusal of one rule is kept for that rule until the person acts on it again,
// and acting on another rule leaves it.
pub fn a_rules_refusal_is_cleared_only_by_acting_on_that_rule_test() {
  let page = project_page.open("p1", 1)
  let refused =
    project_page.governed(
      page,
      projects.SetMode("ci", "auto"),
      projects.GovernDeclined("bad_request", "not yet"),
    )

  assert refused.rule_note == Some(#("ci", project_page.Refusal("not yet")))
  assert refused.notice == None

  let other = project_page.governing(refused, projects.ReadLabels("lint"))
  assert other.rule_note == refused.rule_note

  let same = project_page.governing(refused, projects.SetMode("ci", "observe"))
  assert same.rule_note == None

  let asked = project_page.verdict_asked(refused, "ci")
  assert asked.rule_note == None
}

fn string_of(count: Int) -> String {
  case count {
    0 -> ""
    _ -> "x" <> string_of(count - 1)
  }
}

// A stored write replaces the settings the page holds; a refusal keeps them and
// says why in the daemon's words.
pub fn a_stored_write_replaces_the_settings_and_a_refusal_keeps_them_test() {
  let page = project_page.open("p1", 1000)
  let body =
    json.Object([
      #("project", json.String("p1")),
      #("revision", json.Int(5)),
      #("settings", json.Array([row("check", ["make verify"], "project")])),
    ])

  let stored =
    project_page.settings_settled(page, projects.SettingsStored(body))
  let assert project_page.Held(now) = stored.settings
  assert now.revision == 5

  let refused =
    project_page.settings_settled(
      stored,
      projects.SettingsDeclined("bad_request", "project.check is not a command"),
    )
  assert refused.settings == stored.settings
  assert refused.notice
    == Some(project_page.Refusal("project.check is not a command"))
}

// A later visit counts from zero again, so its first request id must not be
// the id an earlier visit already gave the daemon, which would record nothing.
pub fn two_visits_to_one_project_never_share_a_request_id_test() {
  let first = project_page.open("p1", 1000)
  let second = project_page.open("p1", 2000)

  assert project_page.request_id(first) != project_page.request_id(second)
}

// --- the GitHub source controls ----------------------------------------------------

fn with_source(on: String, presets: List(String)) -> settings_view.Settings {
  let base = held()
  settings_view.Settings(
    ..base,
    settings: list.append(base.settings, [
      settings_view.Setting(
        "github",
        [on],
        settings_view.FromDefault,
        None,
        None,
      ),
      settings_view.Setting(
        "presets",
        presets,
        settings_view.FromProject,
        None,
        None,
      ),
    ]),
  )
}

// The source is a switch that stays off until it is sent, and it asks for no URL.
pub fn the_source_is_switched_by_one_key_and_names_no_url_test() {
  assert project_page.source_changes(held(), project_page.SourceOn)
    == #([#("github", Some(["on"]))], None)
  assert project_page.source_changes(held(), project_page.SourceOff)
    == #([#("github", Some(["off"]))], None)
}

// The switch for replies sends the two words its key takes.
pub fn the_replies_switch_sends_its_keys_words_test() {
  let sent = fn(switch) {
    project_page.source_changes(held(), project_page.RepliesUnread(switch))
  }
  assert sent(project_page.Switched)
    == #([#("github_replies", Some(["allowed"]))], None)
  assert sent(project_page.Unswitched)
    == #([#("github_replies", Some(["held"]))], None)
}

// A preset is added to the words in force once, and removed without the others.
pub fn a_preset_is_added_once_and_removed_alone_test() {
  let settings = with_source("on", ["failed-checks"])
  assert project_page.source_changes(
      settings,
      project_page.PresetTurned("issues-i-open", project_page.Switched),
    )
    == #([#("presets", Some(["issues-i-open", "failed-checks"]))], None)
  assert project_page.source_changes(
      settings,
      project_page.PresetTurned("failed-checks", project_page.Switched),
    )
    == #([#("presets", Some(["failed-checks"]))], None)
  assert project_page.source_changes(
      settings,
      project_page.PresetTurned("failed-checks", project_page.Unswitched),
    )
    == #([#("presets", Some([]))], None)
}

// The allow box takes logins separated by spaces or commas, and a blank box gives
// the key back to its default, which is the owner's own login.
pub fn the_allow_box_is_split_and_a_blank_box_releases_it_test() {
  assert project_page.source_changes(held(), project_page.AllowSet("a, b  c"))
    == #([#("github_allow", Some(["a", "b", "c"]))], None)
  assert project_page.source_changes(held(), project_page.AllowSet("  "))
    == #([#("github_allow", None)], None)
}

// The daemon's catalogue of presets is read as text and an entry with no id is
// left out.
pub fn the_presets_the_daemon_offers_are_decoded_totally_test() {
  let assert Ok(decoded) =
    settings_view.decode_settings(
      json.Object([
        #("project", json.String("p1")),
        #("revision", json.Int(1)),
        #("settings", json.Array([])),
        #(
          "presets",
          json.Array([
            json.Object([
              #("id", json.String("failed-checks")),
              #("title", json.String("Failed checks")),
              #("says", json.String("A check run that fails.")),
            ]),
            json.Object([#("title", json.String("no id"))]),
            json.Int(3),
          ]),
        ),
      ]),
    )
  assert decoded.presets
    == [
      settings_view.Preset(
        "failed-checks",
        "Failed checks",
        "A check run that fails.",
      ),
    ]
}
