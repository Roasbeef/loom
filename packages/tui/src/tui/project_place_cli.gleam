//// `loom project show`, `edit`, `add-session`, `remove-session`, `archive`,
//// `conversation`, `replies`, `send`, `discard`, `notes`, `forget`,
//// `reminders`, `remind`, `cancel-reminder`, `proposals`, `approve` and `decline`: a
//// project as a place to work, from a shell (protocol-change/138, 139, 142, 147 and
//// 159).
////
//// Each verb is a value that `parse` makes and `run` carries out, so the launcher
//// needs one arm for all of them. An edit reads the project first, because the
//// daemon takes a write only with the revision it was written over, and sends
//// every text in one update, so that either all of them are saved or none is.
////
//// An empty text clears a field, so a flag with an empty value is a request and
//// not an absent flag. That is why `edits` reads its own flags.
////
//// The daemon and the file system are reached through functions the caller passes,
//// so this module is tested against stand-ins.
////
//// ## Flow
////
//// `parse` → `edits` → `run` → `edit` → `place_lines`, `talk_lines`,
//// `held_lines`, `proposal_lines`, `note_lines`, `reminder_lines`

import core/json.{type JsonValue}
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import session_view/project_conversation as conversation
import session_view/project_held
import session_view/project_notebook as notebook
import session_view/project_place as place
import session_view/text_hygiene

/// One `projects.*` round trip: the command and its fields, and the reply body or
/// the daemon's own sentence.
pub type Request =
  fn(String, List(#(String, JsonValue))) -> Result(JsonValue, String)

/// Reads a text file, or says why it can't be read.
pub type ReadFile =
  fn(String) -> Result(String, String)

/// What a new text is given as.
pub type Source {
  /// On the command line.
  Words(text: String)

  /// In a file, which is how a person keeps instructions of any length.
  File(path: String)
}

/// One thing to do with the project of the working directory.
pub type Verb {
  /// Print its texts and its sessions.
  Show

  /// Write one or more of its texts.
  Edit(changes: List(#(place.Field, Source)))

  /// Put a session in it, out of any other project.
  AddSession(session: String)

  /// Take a session out of it.
  RemoveSession(session: String)

  /// Put it away.
  Archive

  /// Print what was said to it and what it answered: the newest page, or the one
  /// before a line.
  Conversation(before: Option(Int))

  /// Print the replies the router wrote to people outside the project, which
  /// wait for the owner to send them.
  Replies

  /// Send one of those replies.
  Send(key: String)

  /// Drop one of those replies.
  Discard(key: String)

  /// Print what the router keeps in mind.
  Notes

  /// Drop one of its notes.
  Forget(note: String)

  /// Print what the router is woken for.
  Reminders

  /// Set a reminder: what to look at, how many minutes from now, and how many
  /// hours apart when it repeats.
  Remind(text: String, in_minutes: Int, every_hours: Option(Int))

  /// Take a reminder back, whoever set it.
  CancelReminder(reminder: String)

  /// Print the settings the router proposed.
  Proposals

  /// Rule on one of them.
  Settle(proposal: String, ruling: notebook.Ruling)
}

/// Reads one of these verbs from the words after `loom project`, and gives back
/// the flags that every local command takes. Words that are none of them are
/// `Error(None)`, and one that is written wrongly is refused with the reason.
///
/// ## Examples
///
/// ```gleam
/// assert project_place_cli.parse(["archive"])
///   == Ok(#(project_place_cli.Archive, []))
/// ```
pub fn parse(
  arguments: List(String),
) -> Result(#(Verb, List(String)), Option(String)) {
  case arguments {
    ["show", ..flags] -> Ok(#(Show, flags))
    ["archive", ..flags] -> Ok(#(Archive, flags))
    ["add-session", session, ..flags] -> Ok(#(AddSession(session), flags))
    ["remove-session", session, ..flags] -> Ok(#(RemoveSession(session), flags))
    ["conversation", "--before", line, ..flags] ->
      case int.parse(line) {
        Ok(before) -> Ok(#(Conversation(Some(before)), flags))
        Error(Nil) -> Error(Some("--before needs a number"))
      }
    ["conversation", ..flags] -> Ok(#(Conversation(None), flags))
    ["replies", ..flags] -> Ok(#(Replies, flags))
    ["send", key, ..flags] -> Ok(#(Send(key), flags))
    ["discard", key, ..flags] -> Ok(#(Discard(key), flags))
    ["notes", ..flags] -> Ok(#(Notes, flags))
    ["forget", note, ..flags] -> Ok(#(Forget(note), flags))
    ["reminders", ..flags] -> Ok(#(Reminders, flags))
    ["remind", text, "--in", wait, "--every", gap, ..flags] ->
      case minutes(wait), hours(gap) {
        Ok(wait), Ok(gap) -> Ok(#(Remind(text, wait, Some(gap)), flags))
        _, _ -> Error(Some(remind_usage))
      }
    ["remind", text, "--in", wait, ..flags] ->
      case minutes(wait) {
        Ok(wait) -> Ok(#(Remind(text, wait, None), flags))
        Error(Nil) -> Error(Some(remind_usage))
      }
    ["remind", ..] -> Error(Some(remind_usage))
    ["cancel-reminder", reminder, ..flags] ->
      Ok(#(CancelReminder(reminder), flags))
    ["proposals", ..flags] -> Ok(#(Proposals, flags))
    ["approve", proposal, ..flags] ->
      Ok(#(Settle(proposal, notebook.Approve), flags))
    ["decline", proposal, ..flags] ->
      Ok(#(Settle(proposal, notebook.Decline), flags))
    ["edit", ..rest] ->
      case edits(rest, [], []) {
        #([], _) ->
          Error(Some(
            "edit needs at least one of --name, --description, --instructions, "
            <> "--instructions-file and --routing-note",
          ))
        #(changes, flags) -> Ok(#(Edit(changes), flags))
      }
    _ -> Error(None)
  }
}

const remind_usage =
  "remind needs a text and --in with a time, such as "
  <> "`remind \"check the release\" --in 90m --every 24h`; a time ends in m, h or d, "
  <> "and --every is in hours or days"

/// Minutes from a time such as `90m`, `4h` or `2d`.
fn minutes(written: String) -> Result(Int, Nil) {
  use number <- result.try(int.parse(string.drop_end(written, 1)))

  // The unit is asked for, because a bare number could be read as either.
  case string.last(written) {
    Ok("m") -> Ok(number)
    Ok("h") -> Ok(number * 60)
    Ok("d") -> Ok(number * 1440)
    _ -> Error(Nil)
  }
}

/// Whole hours from a time such as `4h` or `2d`. The daemon repeats by the hour,
/// and rounding would change what the owner asked for.
fn hours(written: String) -> Result(Int, Nil) {
  use found <- result.try(minutes(written))

  // A part of an hour is refused.
  case found % 60 {
    0 -> Ok(found / 60)
    _ -> Error(Nil)
  }
}

/// The texts an `edit` names, in the order they were given, and the other flags.
/// When a field is given twice the last one is used, as for any flag.
fn edits(
  arguments: List(String),
  changes: List(#(place.Field, Source)),
  flags: List(String),
) -> #(List(#(place.Field, Source)), List(String)) {
  case arguments {
    [flag, value, ..rest] ->
      case edit_flag(flag, value) {
        Ok(#(field, source)) ->
          edits(rest, list.key_set(changes, field, source), flags)
        Error(Nil) -> edits([value, ..rest], changes, [flag, ..flags])
      }
    [last] -> #(changes, list.reverse([last, ..flags]))
    [] -> #(changes, list.reverse(flags))
  }
}

/// The field a flag names and where its text is, or nothing for a flag that is
/// not about a text.
fn edit_flag(
  flag: String,
  value: String,
) -> Result(#(place.Field, Source), Nil) {
  case flag {
    "--name" -> Ok(#(place.Name, Words(value)))
    "--description" -> Ok(#(place.Description, Words(value)))
    "--instructions" -> Ok(#(place.Instructions, Words(value)))
    "--instructions-file" -> Ok(#(place.Instructions, File(value)))
    "--routing-note" -> Ok(#(place.RoutingNote, Words(value)))
    _ -> Error(Nil)
  }
}

/// Carries out a verb on a project and says what happened.
///
/// ## Examples
///
/// ```gleam
/// // project_place_cli.run(request, read_file, "p-1a2b3c", project_place_cli.Show)
/// ```
pub fn run(
  request: Request,
  read_file: ReadFile,
  project: String,
  verb: Verb,
) -> Result(String, String) {
  // Each verb is one request, except an edit, which reads first.
  case verb {
    Show -> {
      use found <- result.map(read(request, project))
      string.join(place_lines(found), "\n")
    }
    Edit(changes:) -> edit(request, read_file, project, changes)
    AddSession(session:) -> {
      use _ <- result.map(request(
        "projects.add_session",
        member(project, session),
      ))
      "session " <> text_hygiene.single_line(session) <> " is in this project"
    }
    RemoveSession(session:) -> {
      use _ <- result.map(request(
        "projects.remove_session",
        member(project, session),
      ))
      "session "
      <> text_hygiene.single_line(session)
      <> " is out of this project; nothing in it was changed"
    }
    Archive -> {
      use _ <- result.map(request("projects.archive", named(project)))
      "project "
      <> text_hygiene.single_line(project)
      <> " is archived; `loom project restore` brings it back"
    }
    Conversation(before:) -> {
      // Without a line the daemon answers the newest page.
      let cursor = case before {
        Some(line) -> [#("before", json.Int(line))]
        None -> []
      }

      use body <- result.try(request(
        "projects.conversation",
        list.append(named(project), cursor),
      ))
      use page <- result.map(conversation.decode(body))
      string.join(talk_lines(page), "\n")
    }
    Replies -> {
      use board <- result.map(request("projects.board", named(project)))
      string.join(held_lines(project_held.decode(board)), "\n")
    }
    Send(key:) -> {
      use _ <- result.map(request(
        "projects.settle_reply",
        ruling(project, key, "send"),
      ))
      "the reply is on its way"
    }
    Discard(key:) -> {
      use _ <- result.map(request(
        "projects.settle_reply",
        ruling(project, key, "discard"),
      ))
      "the reply is dropped; nothing was sent"
    }
    Notes -> {
      use board <- result.map(request("projects.board", named(project)))
      string.join(note_lines(notebook.notes(board)), "\n")
    }
    Forget(note:) -> {
      use _ <- result.map(request(
        "projects.drop_note",
        list.append(named(project), [#("note", json.String(note))]),
      ))
      "the note is dropped"
    }
    Reminders -> {
      use found <- result.map(all_reminders(request, project, None, []))
      string.join(reminder_lines(found), "\n")
    }
    Remind(text:, in_minutes:, every_hours:) -> {
      let repeat =
        option.map(every_hours, fn(gap) { [#("every_hours", json.Int(gap))] })
      use _ <- result.map(request(
        "projects.set_reminder",
        list.flatten([
          named(project),
          [#("text", json.String(text)), #("in_minutes", json.Int(in_minutes))],
          option.unwrap(repeat, []),
        ]),
      ))
      "the reminder is set; a repeating one ends after 30 days"
    }
    CancelReminder(reminder:) -> {
      use _ <- result.map(request(
        "projects.drop_reminder",
        list.append(named(project), [#("reminder", json.String(reminder))]),
      ))
      "the reminder is cancelled"
    }
    Proposals -> {
      use board <- result.map(request("projects.board", named(project)))
      string.join(proposal_lines(notebook.proposals(board)), "\n")
    }
    Settle(proposal:, ruling:) -> {
      use _ <- result.map(request(
        "projects.settle_proposal",
        list.append(named(project), [
          #("proposal", json.String(proposal)),
          #("ruling", json.String(notebook.ruling_word(ruling))),
        ]),
      ))
      notebook.ruled_words(ruling)
    }
  }
}

/// The waiting replies, each with where it goes, its text and the word that
/// names it. The text is drawn as untrusted, since a stranger's message shaped
/// it and the owner is about to put their name to it.
fn held_lines(waiting: List(project_held.Held)) -> List(String) {
  case waiting {
    [] -> ["no reply is waiting"]
    _ ->
      list.flat_map(waiting, fn(held) {
        [
          "to " <> text_hygiene.single_line(held.to) <> ":",
          ..list.append(
            text_hygiene.multiline(held.text)
              |> string.split("\n")
              |> list.map(fn(line) { "  " <> line }),
            [
              "  loom project send|discard "
              <> text_hygiene.single_line(held.key),
            ],
          )
        ]
      })
  }
}

/// The proposed settings, each with the value it has and the one proposed. Both
/// are printed whole, because the owner is about to put one in force.
fn proposal_lines(waiting: List(notebook.Proposal)) -> List(String) {
  use <- bool.guard(when: waiting == [], return: ["no setting is proposed"])
  list.flat_map(waiting, fn(proposal) {
    let id = text_hygiene.single_line(proposal.id)

    // A setting with no value has nothing to compare with.
    let before = case proposal.now {
      "" -> []
      now -> indented("now: " <> now)
    }

    list.flatten([
      [notebook.change_words(proposal) <> ":"],
      before,
      indented("proposed: " <> proposal.value),
      indented("why: " <> proposal.reason),
      ["  loom project approve|decline " <> id],
    ])
  })
}

/// The router's notes, each with the owner's words it rests on.
fn note_lines(notes: List(notebook.Note)) -> List(String) {
  use <- bool.guard(when: notes == [], return: ["the router keeps no notes"])
  list.flat_map(notes, fn(note) {
    list.flatten([
      [text_hygiene.single_line(note.id) <> ":"],
      indented(note.text),
      indented("you wrote: " <> note.said),
    ])
  })
}

/// Every page of the reminders. A page that adds nothing new ends the reading,
/// since one that moved while it was read starts again from the first.
fn all_reminders(
  request: Request,
  project: String,
  after: Option(String),
  sofar: List(notebook.Reminder),
) -> Result(List(notebook.Reminder), String) {
  let cursor =
    option.map(after, fn(id) { [#("after", json.String(id))] })
    |> option.unwrap([])
  use body <- result.try(request(
    "projects.reminders",
    list.append(named(project), cursor),
  ))
  let known = list.map(sofar, fn(each) { each.id })
  let fresh =
    notebook.reminders(body)
    |> list.filter(fn(each) { !list.contains(known, each.id) })
  let all = list.append(sofar, fresh)

  // A daemon that says there is more has more after the last one.
  case more_follow(body), list.last(fresh) {
    True, Ok(last) -> all_reminders(request, project, Some(last.id), all)
    True, Error(Nil) | False, _ -> Ok(all)
  }
}

fn more_follow(body: JsonValue) -> Bool {
  case body {
    json.Object(fields) -> list.key_find(fields, "more") == Ok(json.Bool(True))
    _ -> False
  }
}

/// Each reminder as its id and time, with its text indented below. The text may be
/// the router's, so it is cleaned before it reaches a terminal.
fn reminder_lines(waiting: List(notebook.Reminder)) -> List(String) {
  use <- bool.guard(when: waiting == [], return: ["no reminder is set"])
  list.flat_map(waiting, fn(each) {
    [
      text_hygiene.single_line(each.id) <> " (" <> each.when <> "):",
      ..indented(each.text)
    ]
  })
}

fn indented(text: String) -> List(String) {
  string.split(text, "\n") |> list.map(fn(line) { "  " <> line })
}

/// The fields of `projects.settle_reply`. The key goes as the owner typed it,
/// and the daemon answers for one that names no held reply.
fn ruling(
  project: String,
  key: String,
  word: String,
) -> List(#(String, JsonValue)) {
  list.append(named(project), [
    #("key", json.String(key)),
    #("ruling", json.String(word)),
  ])
}

/// Writes the texts over the revision that is in force. A text the daemon would
/// refuse for its length is refused here, in words that say how long it is, and
/// before anything is sent.
fn edit(
  request: Request,
  read_file: ReadFile,
  project: String,
  changes: List(#(place.Field, Source)),
) -> Result(String, String) {
  use written <- result.try(
    list.try_map(changes, fn(change) {
      use text <- result.try(text_from(change.1, read_file))
      use Nil <- result.map(place.acceptable(change.0, text))
      #(change.0, text)
    }),
  )
  use current <- result.try(read(request, project))

  // A daemon from before the routing note would ignore the member and answer as
  // if it had been saved.
  use Nil <- result.try(
    list.try_each(written, fn(change) {
      case list.contains(place.editable(current), change.0) {
        True -> Ok(Nil)
        False -> Error("this daemon's projects have no routing note")
      }
    }),
  )

  let fields =
    list.flatten([
      named(project),
      [#("revision", json.Int(current.revision))],
      list.map(written, fn(change) {
        #(place.key(change.0), json.String(change.1))
      }),
    ])
  use body <- result.try(request("projects.update", fields))
  use now <- result.map(place.decode(body))
  string.join(place_lines(now), "\n")
}

/// A text from where it was given. A file's last line ends in a newline that
/// nobody wrote as part of the text.
fn text_from(source: Source, read_file: ReadFile) -> Result(String, String) {
  case source {
    Words(text:) -> Ok(text)
    File(path:) -> read_file(path) |> result.map(string.trim_end)
  }
}

/// A project's texts and sessions, a line or a block for each.
fn place_lines(found: place.Place) -> List(String) {
  // An active project needs no word, because every other verb needs one.
  let standing = case found.standing {
    place.Active -> ""
    place.Archived -> " (archived)"
  }

  let texts =
    list.flat_map(place.editable(found), fn(field) {
      field_lines(place.label(field), place.text_of(found, field))
    })

  // The daemon sends the newest members, so the count can be more than the rows.
  let sessions = [
    "Sessions: " <> int.to_string(found.member_count),
    ..list.map(found.members, fn(each) {
      "  " <> text_hygiene.single_line(each.session)
    })
  ]

  list.flatten([
    [
      "project " <> text_hygiene.single_line(found.id) <> standing,
      "Folder: " <> text_hygiene.single_line(found.workspace),
    ],
    texts,
    sessions,
  ])
}

/// A text beside its label when it is one line, and below it when it is more.
fn field_lines(label: String, text: String) -> List(String) {
  case string.split(text_hygiene.multiline(text), "\n") {
    [] | [""] -> [label <> ": none"]
    [line] -> [label <> ": " <> line]
    lines -> [label <> ":", ..list.map(lines, fn(line) { "  " <> line })]
  }
}

/// A page of the conversation, oldest first, and how to read further back.
fn talk_lines(page: conversation.Conversation) -> List(String) {
  // The daemon names a line only when there is something above the page.
  let above = case page.earlier {
    Some(line) -> [
      "earlier: loom project conversation --before " <> int.to_string(line),
    ]
    None -> []
  }

  // A project nobody has written to has a page with no entries.
  case page.entries {
    [] -> list.append(above, ["nothing has been said yet"])
    entries -> list.append(above, list.flat_map(entries, entry_lines))
  }
}

/// One entry: who said it above what was said, or a ticket's change on one line.
fn entry_lines(entry: conversation.Entry) -> List(String) {
  // A post is followed by what became of it, and an answer by nothing.
  case entry {
    conversation.Post(text:, extent:, outcome:, ticket:, ..) -> {
      // An answered post has its answer below it, and needs no word here.
      let became = case conversation.outcome_words(outcome, ticket) {
        Some(words) -> ["  (" <> text_hygiene.single_line(words) <> ")"]
        None -> []
      }

      list.append(said("you", text, extent), became)
    }
    conversation.Answer(text:, extent:, ..) -> said("router", text, extent)
    conversation.Message(text:, extent:, want:, options:, ..) -> {
      // A question that has its answer needs nothing more from the reader.
      let who = case want {
        conversation.AnAnswer -> "router asks you"
        conversation.Nothing | conversation.NoLonger -> "router"
      }

      list.append(
        said(who, text, extent),
        list.map(options, fn(each) { "  - " <> each }),
      )
    }
    conversation.Ticket(ticket:, title:, change:, stage:, ..) -> [
      ticket <> " " <> conversation.change_words(change, stage) <> ": " <> title,
    ]
  }
}

/// Something that was said, set in below who said it, with a note when the daemon
/// sent only its start.
fn said(
  who: String,
  text: String,
  extent: conversation.Extent,
) -> List(String) {
  // The daemon sends the start of a text that is too long for a page.
  let rest = case extent {
    conversation.Whole -> []
    conversation.Cut -> ["  (the rest is not shown)"]
  }

  [
    who <> ":",
    ..list.append(
      list.map(string.split(text, "\n"), fn(line) { "  " <> line }),
      rest,
    )
  ]
}

/// Reads and decodes the project's record.
fn read(request: Request, project: String) -> Result(place.Place, String) {
  request("projects.get", named(project)) |> result.try(place.decode)
}

fn named(project: String) -> List(#(String, JsonValue)) {
  [#("project", json.String(project))]
}

fn member(project: String, session: String) -> List(#(String, JsonValue)) {
  list.append(named(project), [#("session", json.String(session))])
}
