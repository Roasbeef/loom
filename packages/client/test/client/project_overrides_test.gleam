//// The precedence rule over a project's own settings (`client/project_overrides`):
//// the project's value, else the file's, else the default.

import client/project_overrides as overrides
import client/project_presets
import client/project_records
import client/project_settings
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import project/model
import tom

fn file_from(text: String) -> overrides.Values {
  let assert Ok(document) = tom.parse(text)
  let assert Ok(settings) = project_settings.from_document(document)
  overrides.file_values(settings)
}

pub fn nothing_held_gives_the_file_test() {
  let file = file_from("[project]\ncheck = \"make check\"\nmax_workers = 6\n")
  let in_force = overrides.effective(file, overrides.none)
  assert in_force == file
  assert in_force.check == Some("make check")
  assert in_force.max_workers == 6
}

pub fn a_held_value_outranks_the_file_for_that_key_only_test() {
  let file = file_from("[project]\ncheck = \"file\"\nsetup = \"file setup\"\n")
  let held = overrides.with(overrides.none, overrides.CheckIs("own"))
  let in_force = overrides.effective(file, held)
  assert in_force.check == Some("own")
  assert in_force.setup == Some("file setup")
}

pub fn a_file_that_changes_moves_every_key_the_project_does_not_hold_test() {
  let held = overrides.with(overrides.none, overrides.CheckIs("own"))
  let before =
    overrides.effective(file_from("[project]\nsetup = \"a\"\n"), held)
  let after = overrides.effective(file_from("[project]\nsetup = \"b\"\n"), held)
  assert before.check == after.check
  assert before.setup == Some("a")
  assert after.setup == Some("b")
}

pub fn the_source_says_where_each_value_came_from_test() {
  let file = file_from("[project]\ncheck = \"file\"\n")
  let held = overrides.with(overrides.none, overrides.SetupIs("own"))
  assert overrides.source_of(file, held, overrides.SetupKey)
    == overrides.FromProject
  assert overrides.source_of(file, held, overrides.CheckKey)
    == overrides.FromFile
  assert overrides.source_of(file, held, overrides.PublishKey)
    == overrides.FromDefault
}

pub fn a_file_value_equal_to_the_default_reads_as_the_default_test() {
  let file = file_from("[project]\nmax_workers = 4\n")
  assert overrides.source_of(file, overrides.none, overrides.MaxWorkersKey)
    == overrides.FromDefault
}

pub fn releasing_a_key_gives_it_back_test() {
  let held = overrides.with(overrides.none, overrides.MaxWorkersIs(9))
  assert overrides.without(held, overrides.MaxWorkersKey) == overrides.none
}

pub fn every_key_round_trips_its_words_test() {
  let words = [
    #(overrides.CheckKey, ["make check"]),
    #(overrides.SetupKey, ["make deps"]),
    #(overrides.PublishKey, ["pull_request"]),
    #(overrides.MaxWorkersKey, ["8"]),
    #(overrides.ProtectedPathsKey, ["Makefile", ".github/**"]),
    #(overrides.GithubKey, ["on"]),
    #(overrides.AllowKey, ["alice", "bob"]),
    #(overrides.PresetsKey, ["failed-checks", "allowed-comments"]),
    #(overrides.RepliesKey, ["allowed"]),
    #(overrides.PlaceKey, ["runner/repo"]),
  ]
  assert list.map(words, fn(each) { each.0 }) == overrides.keys
  assert result.all(
      list.map(words, fn(each) {
        overrides.parse(each.0, each.1) |> result.map(overrides.words)
      }),
    )
    == Ok(words)
}

pub fn protected_paths_may_be_held_empty_test() {
  assert overrides.parse(overrides.ProtectedPathsKey, [])
    == Ok(overrides.ProtectedPathsAre([]))
}

pub fn a_setting_record_round_trips_through_the_ledger_line_test() {
  let record =
    project_records.SettingChanged(
      key: "protected_paths",
      values: Some(["a", "b"]),
      by: "owner",
      at_ms: 12,
    )
  let line = project_records.encode_record(record)
  assert project_records.decode_line(line) == Ok(project_records.Host(record))
  let released =
    project_records.SettingChanged(
      key: "check",
      values: None,
      by: "owner",
      at_ms: 13,
    )
  assert project_records.decode_line(project_records.encode_record(released))
    == Ok(project_records.Host(released))
}

pub fn the_source_keys_refuse_what_the_file_would_refuse_test() {
  assert result.is_error(overrides.parse(overrides.GithubKey, ["maybe"]))
  assert result.is_error(overrides.parse(overrides.GithubKey, []))
  assert result.is_error(overrides.parse(overrides.AllowKey, ["a b"]))
  assert result.is_error(overrides.parse(overrides.PresetsKey, ["everything"]))
}

pub fn presets_are_kept_once_in_the_catalogues_order_test() {
  assert overrides.parse(overrides.PresetsKey, [
      "allowed-comments",
      "failed-checks",
      "allowed-comments",
    ])
    == Ok(overrides.PresetsAre(["failed-checks", "allowed-comments"]))
}

pub fn a_project_with_no_source_in_the_file_reads_none_until_it_turns_one_on_test() {
  let file = overrides.file_values(project_settings.defaults)
  assert overrides.sources_in_force(file).github == None
  let held =
    overrides.none
    |> overrides.with(overrides.GithubIs(overrides.SourceOn))
    |> overrides.with(overrides.AllowIs(["alice"]))
    |> overrides.with(overrides.PresetsAre(["failed-checks"]))
  let sources = overrides.sources_in_force(overrides.effective(file, held))
  let assert Some(github) = sources.github
  assert github.allow == ["alice"]
  assert github.bots == []
  assert list.map(sources.rules, fn(rule) { rule.name }) == ["failed-checks"]
}

pub fn a_preset_rule_starts_in_observe_and_names_its_senders_test() {
  assert list.all(project_presets.all, fn(preset) {
    let rule = project_presets.rule_of(preset)
    rule.mode == model.Observe && rule.senders != []
  })
}

pub fn a_file_rule_of_the_same_name_keeps_its_place_test() {
  let file_rule = project_presets.rule_of(project_presets.FailedChecks)
  assert project_presets.rules(["failed-checks"], [file_rule]) == []
}

// The words are exact, because one of them lets text leave with nobody reading
// it first, and a project that set nothing holds every reply.
pub fn the_replies_key_takes_two_words_and_holds_by_default_test() {
  assert overrides.effective(file_from(""), overrides.none).replies
    == overrides.HoldEvery
  assert overrides.parse(overrides.RepliesKey, ["allowed"])
    == Ok(overrides.RepliesAre(overrides.SendToAllowed))
  assert overrides.parse(overrides.RepliesKey, ["held"])
    == Ok(overrides.RepliesAre(overrides.HoldEvery))
  assert result.is_error(overrides.parse(overrides.RepliesKey, ["yes"]))
  assert result.is_error(overrides.parse(overrides.RepliesKey, []))
}

// Local work is on unless the file refuses it, and a file that refuses it can't
// also name a command to run here.
pub fn local_work_is_the_files_and_excludes_its_commands_test() {
  let read = fn(text) {
    let assert Ok(document) = tom.parse("[project]\n" <> text)
      as "the table parses"
    project_settings.from_document(document)
    |> result.map(fn(settings) { settings.local_work })
  }
  assert read("") == Ok(project_settings.LocalWorkAllowed)
  assert read("local_work = \"allowed\"\ncheck = \"make\"")
    == Ok(project_settings.LocalWorkAllowed)
  assert read("local_work = \"refused\"")
    == Ok(project_settings.LocalWorkRefused)
  assert result.is_error(read("local_work = \"refused\"\ncheck = \"make\""))
  assert result.is_error(read("local_work = \"refused\"\nsetup = \"make\""))
  assert result.is_error(read("local_work = false"))
}

pub fn the_number_of_reminders_is_the_files_and_bounded_test() {
  let read = fn(text) {
    let assert Ok(document) = tom.parse("[project]\n" <> text)
      as "the table parses"
    project_settings.from_document(document)
  }
  let assert Ok(none) = read("max_reminders = 0") as "none is a choice"
  assert none.max_reminders == 0
  let assert Ok(absent) = read("") as "an empty table is the defaults"
  assert absent.max_reminders == 50
  let assert Error(_) = read("max_reminders = 201") as "over the bound"
}
