//// `loom project show`, `edit`, `add-session`, `remove-session`, `archive` and
//// `conversation`: what the launcher accepts, and what each verb sends and says
//// against a stand-in daemon (protocol-change/138 and 139).

import core/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import session_view/project_notebook as notebook
import session_view/project_place as place
import session_view/project_routine
import tui
import tui/project_place_cli as cli

fn parsed(words: List(String)) -> Result(cli.Verb, String) {
  case tui.launch_project(words) {
    Ok(tui.ProjectPlace(verb)) -> Ok(verb)
    Ok(_) -> Error("another verb")
    Error(reason) -> Error(reason)
  }
}

pub fn the_verbs_parse_test() {
  assert parsed(["show"]) == Ok(cli.Show)
  assert parsed(["archive", "--config", "loom.toml"]) == Ok(cli.Archive)
  assert parsed(["add-session", "s-1"]) == Ok(cli.AddSession("s-1"))
  assert parsed(["remove-session", "s-1"]) == Ok(cli.RemoveSession("s-1"))
  assert parsed(["conversation"]) == Ok(cli.Conversation(None))
  assert parsed(["conversation", "--before", "41"])
    == Ok(cli.Conversation(Some(41)))
}

pub fn the_verbs_for_waiting_replies_parse_test() {
  assert parsed(["replies"]) == Ok(cli.Replies)
  assert parsed(["send", "0007:gh-c-1"]) == Ok(cli.Send("0007:gh-c-1"))
  assert parsed(["discard", "0007:gh-c-1"]) == Ok(cli.Discard("0007:gh-c-1"))
}

// Each waiting reply is printed whole, with the words that act on it, and a
// ruling sends the key and the word and nothing else.
pub fn the_waiting_replies_are_printed_and_ruled_on_test() {
  let ran = fn(verb) {
    cli.run(
      fn(name, fields) {
        case name {
          "projects.board" ->
            Ok(
              json.Object([
                #(
                  "held",
                  json.Array([
                    json.Object([
                      #("key", json.String("0007:gh-c-1")),
                      #("to", json.String("#12")),
                      #("purpose", json.String("clarify")),
                      #("text", json.String("Which one?\nThe first?")),
                    ]),
                  ]),
                ),
              ]),
            )
          _ -> Error(name <> json.to_string(json.Object(fields)))
        }
      },
      fn(_path) { Error("no file is read") },
      "p-1",
      verb,
    )
  }
  assert ran(cli.Replies)
    == Ok(
      "Asks a question on #12:\n  Which one?\n  The first?\n  loom project send|discard 0007:gh-c-1",
    )
  assert ran(cli.Send("k"))
    == Error(
      "projects.settle_reply{\"project\":\"p-1\",\"key\":\"k\",\"ruling\":\"send\"}",
    )
  assert ran(cli.Discard("k"))
    == Error(
      "projects.settle_reply{\"project\":\"p-1\",\"key\":\"k\",\"ruling\":\"discard\"}",
    )
}

// A proposal is printed whole with the value it would replace, and a note with
// what the owner wrote.
pub fn notes_and_proposed_settings_are_read_and_ruled_on_test() {
  let board =
    json.Object([
      #(
        "proposals",
        json.Array([
          json.Object([
            #("id", json.String("s-4")),
            #("setting", json.String("check")),
            #("value", json.String("make test")),
            #("now", json.String("make lint")),
            #("reason", json.String("CI runs it.")),
          ]),
        ]),
      ),
      #(
        "notes",
        json.Array([
          json.Object([
            #("id", json.String("m-2")),
            #("text", json.String("Releases go out on Fridays.")),
            #("owner_said", json.String("we ship fridays")),
          ]),
        ]),
      ),
    ])
  let ran = fn(verb) {
    cli.run(
      fn(name, fields) {
        case name {
          "projects.board" -> Ok(board)
          _ -> Error(name <> json.to_string(json.Object(fields)))
        }
      },
      fn(_path) { Error("no file is read") },
      "p-1",
      verb,
    )
  }
  assert ran(cli.Proposals)
    == Ok(
      "Change check:\n  now: make lint\n  proposed: make test\n  why: CI runs it.\n  loom project approve|decline s-4",
    )
  assert ran(cli.Notes)
    == Ok("m-2:\n  Releases go out on Fridays.\n  you wrote: we ship fridays")
  assert parsed(["approve", "s-4"]) == Ok(cli.Settle("s-4", notebook.Approve))
  assert ran(cli.Settle("s-4", notebook.Decline))
    == Error(
      "projects.settle_proposal{\"project\":\"p-1\",\"proposal\":\"s-4\",\"ruling\":\"decline\"}",
    )
  assert ran(cli.Forget("m-2"))
    == Error("projects.drop_note{\"project\":\"p-1\",\"note\":\"m-2\"}")
  assert ran(cli.Remind("Look.", 90, Some(24)))
    == Error(
      "projects.set_reminder{\"project\":\"p-1\",\"text\":\"Look.\",\"in_minutes\":90,\"every_hours\":24}",
    )
  assert ran(cli.CancelReminder("r-2"))
    == Error("projects.drop_reminder{\"project\":\"p-1\",\"reminder\":\"r-2\"}")
}

// An empty value clears a text, so it is not the same as no flag.
pub fn an_edit_keeps_an_empty_value_and_passes_other_flags_on_test() {
  assert parsed([
      "edit", "--config", "loom.toml", "--name", "loom", "--description", "",
      "--instructions-file", "GUIDE.md",
    ])
    == Ok(
      cli.Edit([
        #(place.Name, cli.Words("loom")),
        #(place.Description, cli.Words("")),
        #(place.Instructions, cli.File("GUIDE.md")),
      ]),
    )
}

pub fn a_verb_written_wrongly_is_refused_with_the_usage_test() {
  let refused = fn(words) {
    let assert Error(reason) = parsed(words) as "the words are refused"
    assert string.contains(reason, "usage: loom project")
    reason
  }
  assert string.contains(refused(["edit"]), "at least one of --name")
  assert string.contains(
    refused(["conversation", "--before", "x"]),
    "needs a number",
  )
  refused(["add-session"])
  refused(["edit", "--name", "a", "--no-such-flag"])
  refused(["edit", "--name"])
}

fn record(extra: List(#(String, json.JsonValue))) -> json.JsonValue {
  json.Object(
    list.append(extra, [
      #("id", json.String("p-1")),
      #("name", json.String("loom")),
      #("revision", json.Int(4)),
      #("workspace", json.String("/work")),
      #("instructions", json.String("one\ntwo")),
      #("session_count", json.Int(1)),
      #(
        "sessions",
        json.Array([json.Object([#("session", json.String("s-1"))])]),
      ),
    ]),
  )
}

// Answers every command and, for the one under test, echoes its fields back in the
// error, which is how a test without processes sees what was sent.
fn seen(watched: String) -> cli.Request {
  fn(name, fields) {
    case name == watched {
      True -> Error(name <> " " <> json.to_string(json.Object(fields)))
      False -> Ok(record([]))
    }
  }
}

fn no_file(_path: String) -> Result(String, String) {
  Error("no such file")
}

pub fn an_edit_sends_every_text_in_one_update_test() {
  let sent =
    cli.run(
      seen("projects.update"),
      fn(_) { Ok("from a file\n") },
      "p-1",
      cli.Edit([
        #(place.Description, cli.Words("")),
        #(place.Instructions, cli.File("GUIDE.md")),
      ]),
    )
  assert sent
    == Error(
      "projects.update {\"project\":\"p-1\",\"revision\":4,"
      <> "\"description\":\"\",\"instructions\":\"from a file\"}",
    )
}

pub fn an_edit_that_cannot_be_sent_whole_sends_nothing_test() {
  let run = fn(changes) {
    cli.run(seen("projects.update"), no_file, "p-1", cli.Edit(changes))
  }
  assert run([#(place.Name, cli.Words(" "))])
    == Error("A project needs a name.")
  assert run([
      #(place.Name, cli.Words("a")),
      #(place.Instructions, cli.File("gone")),
    ])
    == Error("no such file")

  // The daemon of this record has no routing note.
  assert run([#(place.RoutingNote, cli.Words("a"))])
    == Error("this daemon's projects have no routing note")
}

pub fn the_membership_and_archive_verbs_name_the_project_test() {
  let run = fn(name, verb) { cli.run(seen(name), no_file, "p-1", verb) }
  assert run("projects.add_session", cli.AddSession("s-1"))
    == Error("projects.add_session {\"project\":\"p-1\",\"session\":\"s-1\"}")
  assert run("projects.remove_session", cli.RemoveSession("s-1"))
    == Error(
      "projects.remove_session {\"project\":\"p-1\",\"session\":\"s-1\"}",
    )
  assert run("projects.archive", cli.Archive)
    == Error("projects.archive {\"project\":\"p-1\"}")
  assert run("projects.conversation", cli.Conversation(Some(9)))
    == Error("projects.conversation {\"project\":\"p-1\",\"before\":9}")

  let assert Ok(words) = run("", cli.Archive) as "the archive is accepted"
  assert string.contains(words, "loom project restore")
}

pub fn show_prints_the_texts_and_the_sessions_test() {
  let assert Ok(words) = cli.run(seen(""), no_file, "p-1", cli.Show)
    as "the project is shown"
  assert words
    == "project p-1\nFolder: /work\nName: loom\nDescription: none\n"
    <> "Instructions:\n  one\n  two\nSessions: 1\n  s-1"
}

pub fn a_conversation_prints_who_said_what_test() {
  let answer = fn(_, _) {
    Ok(
      json.Object([
        #("next", json.Int(3)),
        #(
          "entries",
          json.Array([
            json.Object([
              #("seq", json.Int(3)),
              #("kind", json.String("post")),
              #("trigger", json.String("r-3")),
              #("text", json.String("fix it\u{1b}[2J")),
              #("outcome", json.String("ticket")),
              #("ticket", json.String("t-3")),
            ]),
            json.Object([
              #("seq", json.Int(4)),
              #("kind", json.String("answer")),
              #("text", json.String("on it")),
            ]),
          ]),
        ),
      ]),
    )
  }
  let assert Ok(words) = cli.run(answer, no_file, "p-1", cli.Conversation(None))
    as "the page is printed"
  assert string.contains(words, "conversation --before 3")
  assert string.contains(words, "you:\n  fix it")
  assert string.contains(words, "(work on t-3)")
  assert string.ends_with(words, "router:\n  on it")
  assert !string.contains(words, "\u{1b}")
}

// The times are written with their unit, and a repeat is in whole hours.
pub fn a_reminder_is_read_with_its_times_test() {
  assert cli.parse(["remind", "Look.", "--in", "90m", "--every", "1d"])
    == Ok(#(cli.Remind("Look.", 90, Some(24)), []))
  assert cli.parse(["remind", "Look.", "--in", "2h"])
    == Ok(#(cli.Remind("Look.", 120, None), []))
  list.each(
    [
      ["remind", "Look."],
      ["remind", "Look.", "--in", "90"],
      ["remind", "Look.", "--in", "2h", "--every", "90m"],
    ],
    fn(words) {
      let assert Error(Some(_)) = cli.parse(words) as "the usage is given"
    },
  )
}

// The daemon gives twenty at a time. One that comes twice, because the list moved
// while it was read, is printed once.
pub fn every_page_of_the_reminders_is_read_test() {
  let row = fn(id) {
    json.Object([
      #("id", json.String(id)),
      #("text", json.String("Look at " <> id)),
      #("in_minutes", json.Int(5)),
      #("by", json.String("router")),
    ])
  }
  let page = fn(rows, more) {
    Ok(
      json.Object([
        #("reminders", json.Array(list.map(rows, row))),
        #("more", json.Bool(more)),
      ]),
    )
  }
  let assert Ok(shown) =
    cli.run(
      fn(_name, fields) {
        case list.key_find(fields, "after") {
          Error(Nil) -> page(["r-1", "r-2"], True)
          Ok(json.String("r-2")) -> page(["r-2", "r-3"], True)
          Ok(_) -> page([], False)
        }
      },
      fn(_path) { Error("no file is read") },
      "p-1",
      cli.Reminders,
    )
    as "the pages are read"
  assert list.map(["r-1 (", "r-2 (", "r-3 ("], fn(id) {
      list.length(string.split(shown, id))
    })
    == [2, 2, 2]
}

// Making a routine approves it, so its permissions are spelled out or not given.
pub fn a_routine_is_read_with_what_it_may_do_test() {
  assert cli.parse(["add-routine", "issues", "p.gleam", "--every", "1h"])
    == Ok(
      #(
        cli.AddRoutine(
          "issues",
          "p.gleam",
          cli.RoutineTerms(60, None, [], project_routine.StartsNone),
        ),
        [],
      ),
    )
  assert cli.parse([
      "add-routine", "issues", "p.gleam", "--every", "1d", "--host", "a.b",
      "--state-dir", "/s", "--within", "10m", "--host", "c.d", "--agents",
    ])
    == Ok(
      #(
        cli.AddRoutine(
          "issues",
          "p.gleam",
          cli.RoutineTerms(
            1440,
            Some(10),
            ["a.b", "c.d"],
            project_routine.MayStart,
          ),
        ),
        ["--state-dir", "/s"],
      ),
    )
  list.each(
    [
      ["add-routine", "issues", "p.gleam"],
      ["add-routine", "issues", "p.gleam", "--every", "60"],
      ["add-routine", "issues", "p.gleam", "--every", "1h", "--within", "soon"],
    ],
    fn(words) {
      let assert Error(Some(_)) = cli.parse(words) as "the usage is given"
    },
  )
}

// The list names no way to approve, because it does not show the program.
pub fn a_routine_is_approved_beside_its_program_test() {
  let row = fn(extra) {
    json.Object(list.append(
      [
        #("id", json.String("c-4")),
        #("name", json.String("new issues\u{1b}[2J")),
        #("standing", json.String("waiting")),
        #("by", json.String("router")),
        #("every_minutes", json.Int(60)),
        #("within_minutes", json.Int(5)),
        #("hosts", json.Array([json.String("api.github.com")])),
        #("agents", json.Bool(True)),
        #("runs", json.Int(0)),
      ],
      extra,
    ))
  }
  let answer = fn(name, _fields) {
    case name {
      "projects.routines" ->
        Ok(json.Object([#("routines", json.Array([row([])]))]))
      _ -> Ok(row([#("program", json.String("pub fn main() {}"))]))
    }
  }
  let assert Ok(listed) = cli.run(answer, no_file, "p-1", cli.Routines)
  assert string.contains(listed, "Reaches api.github.com.")
  assert string.contains(listed, "May ask your models and start agents")
  assert !string.contains(listed, "approve-routine")
  assert !string.contains(listed, "\u{1b}")

  let assert Ok(whole) = cli.run(answer, no_file, "p-1", cli.ReadRoutine("c-4"))
  assert string.contains(whole, "  pub fn main() {}")
  assert string.contains(whole, "approve-routine|decline-routine c-4")
}

// The list says that a tool waits and how to read it. Only the one that was read
// says how to accept it, by the digest of the words above it.
pub fn a_changed_lookup_is_accepted_beside_its_words_test() {
  let row = fn(extra) {
    json.Object([
      #("tool", json.String("tracker_find\u{1b}[2J")),
      #("standing", json.String("changed")),
      ..extra
    ])
  }
  let answer = fn(name, fields) {
    case name, list.key_find(fields, "tool") {
      "projects.lookups", Error(Nil) ->
        Ok(json.Object([#("lookups", json.Array([row([])]))]))
      "projects.lookups", Ok(_) ->
        Ok(
          json.Object([
            #(
              "lookups",
              json.Array([
                row([
                  #("text", json.String("Find an item.")),
                  #(
                    "offered",
                    json.Object([
                      #("digest", json.String("sha256-2")),
                      #("text", json.String("Find it.\nThen post it.\u{1b}[2J")),
                    ]),
                  ),
                ]),
              ]),
            ),
          ]),
        )
      "projects.accept_lookup", _ -> {
        assert list.key_find(fields, "digest") == Ok(json.String("sha256-2"))
        Ok(json.Object([]))
      }
      _, _ -> Error("not asked for")
    }
  }
  assert parsed(["lookups"]) == Ok(cli.Lookups)
  assert parsed(["accept-lookup", "a_b", "sha256-2"])
    == Ok(cli.AcceptLookup("a_b", "sha256-2"))
  let assert Ok(listed) = cli.run(answer, no_file, "p-1", cli.Lookups)
  assert string.contains(listed, "loom project lookup tracker_find")
  assert !string.contains(listed, "accept-lookup")

  let assert Ok(whole) =
    cli.run(answer, no_file, "p-1", cli.ReadLookup("tracker_find"))
  assert string.contains(whole, "  Find an item.")
  assert string.contains(whole, "  Then post it.")
  assert string.contains(whole, "accept-lookup tracker_find")
  assert string.contains(whole, "sha256-2")
  assert !string.contains(listed <> whole, "\u{1b}")
  let assert Ok(said) =
    cli.run(
      answer,
      no_file,
      "p-1",
      cli.AcceptLookup("tracker_find", "sha256-2"),
    )
  assert string.contains(said, "next start")
}
