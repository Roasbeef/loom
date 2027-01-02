//// `loom project show`, `edit`, `add-session`, `remove-session`, `archive`,
//// `conversation`, `replies`, `send`, `discard`, `notes`, `forget`,
//// `reminders`, `remind`, `cancel-reminder`, `routines`, `routine`, `add-routine`,
//// `approve-routine`, `decline-routine`, `drop-routine`, `lookups`, `lookup`, `accept-lookup`, `proposals`, `approve` and `decline`: a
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
//// `held_lines`, `proposal_lines`, `note_lines`, `reminder_lines`, `routine_lines`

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
import session_view/project_routine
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

  /// Print the project's code routines.
  Routines

  /// Print one of them with its program.
  ReadRoutine(routine: String)

  /// Make one from a program in a file, which also approves it.
  AddRoutine(name: String, file: String, terms: RoutineTerms)

  /// Approve one that waits, start one that has stopped, or decline one.
  SettleRoutine(routine: String, ruling: notebook.Ruling)

  /// Remove one, whoever asked for it.
  DropRoutine(routine: String)

  /// Print the tools the router looks things up with.
  Lookups

  /// Print what the server says about one of them, and what it says now if that
  /// waits.
  ReadLookup(tool: String)

  /// Accept the form of one that has this digest.
  AcceptLookup(tool: String, digest: String)

  /// Print the settings the router proposed.
  Proposals

  /// Rule on one of them.
  Settle(proposal: String, ruling: notebook.Ruling)
}

/// What an `add-routine` says beside the name and the file.
pub type RoutineTerms {
  RoutineTerms(
    /// Minutes from the start of one run to the start of the next.
    every_minutes: Int,
    /// The most minutes one run may take, or none for the daemon's default.
    within_minutes: Option(Int),
    /// The hosts it reaches.
    hosts: List(String),
    /// Whether it may start agents.
    agents: project_routine.Agents,
  )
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
    ["routines", ..flags] -> Ok(#(Routines, flags))
    ["routine", routine, ..flags] -> Ok(#(ReadRoutine(routine), flags))
    ["add-routine", name, file, "--every", gap, ..rest] ->
      case minutes(gap) {
        Ok(every_minutes) -> {
          let bare =
            RoutineTerms(
              every_minutes:,
              within_minutes: None,
              hosts: [],
              agents: project_routine.StartsNone,
            )
          use #(terms, flags) <- result.map(
            routine_terms(rest, bare, [])
            |> result.replace_error(Some(routine_usage)),
          )
          #(AddRoutine(name, file, terms), flags)
        }
        Error(Nil) -> Error(Some(routine_usage))
      }
    ["add-routine", ..] -> Error(Some(routine_usage))
    ["approve-routine", routine, ..flags] ->
      Ok(#(SettleRoutine(routine, notebook.Approve), flags))
    ["decline-routine", routine, ..flags] ->
      Ok(#(SettleRoutine(routine, notebook.Decline), flags))
    ["drop-routine", routine, ..flags] -> Ok(#(DropRoutine(routine), flags))
    ["lookups", ..flags] -> Ok(#(Lookups, flags))
    ["lookup", tool, ..flags] -> Ok(#(ReadLookup(tool), flags))
    ["accept-lookup", tool, digest, ..flags] ->
      Ok(#(AcceptLookup(tool, digest), flags))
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

const routine_usage =
  "add-routine needs a name, a file with the program and --every with a time, such as "
  <> "`add-routine \"new issues\" issues.gleam --every 1h --within 5m --host "
  <> "api.github.com --agents`; a time ends in m, h or d, --host may be repeated, "
  <> "and --agents lets it ask your models and start agents"

/// Reads what follows `--every`, and gives back the flags that are not a
/// routine's.
fn routine_terms(
  arguments: List(String),
  terms: RoutineTerms,
  flags: List(String),
) -> Result(#(RoutineTerms, List(String)), Nil) {
  // Each arm takes one flag with its value. What is left over is for the caller.
  case arguments {
    [] -> Ok(#(terms, list.reverse(flags)))
    ["--within", limit, ..rest] -> {
      use within <- result.try(minutes(limit))
      routine_terms(
        rest,
        RoutineTerms(..terms, within_minutes: Some(within)),
        flags,
      )
    }
    ["--host", host, ..rest] ->
      routine_terms(
        rest,
        RoutineTerms(..terms, hosts: list.append(terms.hosts, [host])),
        flags,
      )
    ["--agents", ..rest] ->
      routine_terms(
        rest,
        RoutineTerms(..terms, agents: project_routine.MayStart),
        flags,
      )
    [other, ..rest] -> routine_terms(rest, terms, [other, ..flags])
  }
}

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
    Routines -> {
      use body <- result.map(request("projects.routines", named(project)))
      string.join(routine_lines(project_routine.routines(body)), "\n")
    }
    Lookups -> {
      use body <- result.map(request("projects.lookups", named(project)))
      string.join(lookup_lines(body), "\n")
    }
    ReadLookup(tool:) -> {
      use body <- result.map(request(
        "projects.lookups",
        list.append(named(project), [#("tool", json.String(tool))]),
      ))
      string.join(lookup_lines(body), "\n")
    }
    AcceptLookup(tool:, digest:) -> {
      use _ <- result.map(request(
        "projects.accept_lookup",
        list.append(named(project), [
          #("tool", json.String(tool)),
          #("digest", json.String(digest)),
        ]),
      ))
      "accepted; the router has the tool from the daemon's next start"
    }
    ReadRoutine(routine:) -> {
      use body <- result.try(request(
        "projects.routine",
        a_routine(project, routine),
      ))
      use found <- result.map(
        project_routine.decode(body)
        |> result.replace_error("the daemon's answer can't be read"),
      )
      string.join(whole_routine(found), "\n")
    }
    AddRoutine(name:, file:, terms:) -> {
      use source <- result.try(read_file(file))
      use _ <- result.map(request(
        "projects.create_routine",
        list.append(named(project), routine_fields(name, source, terms)),
      ))
      "the routine is approved; its first run starts within a minute"
    }
    SettleRoutine(routine:, ruling:) -> {
      use _ <- result.map(request(
        "projects.settle_routine",
        list.append(a_routine(project, routine), [
          #("ruling", json.String(notebook.ruling_word(ruling))),
        ]),
      ))
      project_routine.ruled_words(ruling)
    }
    DropRoutine(routine:) -> {
      use _ <- result.map(request(
        "projects.drop_routine",
        a_routine(project, routine),
      ))
      "the routine is removed"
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

/// What waits to be sent, each with what it does, its text and the word that
/// names it. The text is drawn as untrusted, since a stranger's message shaped
/// it and the owner is about to put their name to it.
fn held_lines(waiting: List(project_held.Held)) -> List(String) {
  case waiting {
    [] -> ["no reply is waiting"]
    _ ->
      list.flat_map(waiting, fn(held) {
        [
          project_held.heading(held) <> ":",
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

/// The router's lookups. A server's words are there only where one was asked for,
/// and are printed whole, because the owner is about to rule on them.
fn lookup_lines(body: json.JsonValue) -> List(String) {
  let rows = notebook.lookups(body)
  use <- bool.guard(when: rows == [], return: [
    "the router looks nothing up",
  ])
  list.flat_map(rows, fn(lookup) {
    let name = text_hygiene.single_line(lookup.tool)

    // The list of all of them has no words.
    let said = case lookup.text {
      "" -> []
      text -> indented(text)
    }

    // A changed tool says how to read it, and once read, how to accept it.
    let next = case lookup.standing, lookup.offered {
      notebook.InUse, _ -> []
      notebook.Changed, None -> [
        "  its server changed it, so the router goes without: "
        <> "loom project lookup "
        <> name,
      ]
      notebook.Changed, Some(#(digest, text)) ->
        list.flatten([
          ["  its server now says:"],
          indented(text),
          [
            "  loom project accept-lookup "
            <> name
            <> " "
            <> text_hygiene.single_line(digest),
          ],
        ])
    }

    list.flatten([[name <> ":"], said, next])
  })
}

/// The router's notes, each with the words it rests on.
fn note_lines(notes: List(notebook.Note)) -> List(String) {
  use <- bool.guard(when: notes == [], return: ["the router keeps no notes"])
  list.flat_map(notes, fn(note) {
    list.flatten([
      [text_hygiene.single_line(note.id) <> ":"],
      indented(note.text),
      indented(
        case note.from {
          None -> "you wrote: "
          Some(sender) -> sender <> " wrote: "
        }
        <> note.said,
      ),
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

/// The fields that name one routine.
fn a_routine(project: String, routine: String) -> List(#(String, JsonValue)) {
  list.append(named(project), [#("routine", json.String(routine))])
}

/// The fields of a `projects.create_routine` beside the project.
fn routine_fields(
  name: String,
  source: String,
  terms: RoutineTerms,
) -> List(#(String, JsonValue)) {
  let limit =
    option.map(terms.within_minutes, fn(most) {
      [#("within_minutes", json.Int(most))]
    })
    |> option.unwrap([])
  [
    #("name", json.String(name)),
    #("program", json.String(source)),
    #("every_minutes", json.Int(terms.every_minutes)),
    #("hosts", json.Array(list.map(terms.hosts, json.String))),
    #("agents", json.Bool(terms.agents == project_routine.MayStart)),
    ..limit
  ]
}

/// Each routine as its id and name, with what it may do and how it went below. A
/// routine that waits is not offered for approval here, but where its program is.
fn routine_lines(routines: List(project_routine.Routine)) -> List(String) {
  use <- bool.guard(when: routines == [], return: ["no routine is set up"])
  list.flat_map(routines, fn(each) {
    list.flatten([
      [each.id <> " (" <> each.name <> "):"],
      indented(project_routine.facts(each)),
      indented(project_routine.last_words(each)),
      case each.standing {
        project_routine.Waiting | project_routine.Stopped ->
          indented("loom project routine " <> each.id <> " shows its program")
        project_routine.Active -> []
      },
    ])
  })
}

/// One routine with what its last run said and its program, and what the owner can
/// do about it.
fn whole_routine(routine: project_routine.Routine) -> List(String) {
  // A quiet run leaves no heading behind.
  let said = case routine.last {
    Some(#(_, text)) if text != "" -> ["", "last run:", ..indented(text)]
    Some(_) | None -> []
  }

  // The commands stand under the program, where its reader ends up.
  let next = case routine.standing {
    project_routine.Waiting -> [
      "loom project approve-routine|decline-routine " <> routine.id,
    ]
    project_routine.Stopped -> [
      "loom project approve-routine " <> routine.id <> " starts it again",
    ]
    project_routine.Active -> []
  }

  list.flatten([
    [routine.id <> " (" <> routine.name <> "):"],
    indented(project_routine.facts(routine)),
    indented(project_routine.last_words(routine)),
    said,
    ["", "program:"],
    indented(option.unwrap(routine.program, "(not sent)")),
    ["", ..next],
  ])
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
