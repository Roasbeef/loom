//// The project reads and the answer behind the owner's home page
//// (protocol-change/106, the addendum on the web view).
////
//// The home page draws a Projects section and a ticket page. Their facts are
//// the ones the `projects.*` control commands serve, from the same actors, so a
//// ticket reads the same on the web page and in the terminal. This module is
//// the daemon's side of three page reads: every project's first board page, one
//// ticket, and an answer to a ticket's question. It returns the daemon's JSON
//// untouched, because decoding, ordering and wording belong to
//// `session_view/project_board`, which both surfaces share.
////
//// Nothing here decides who may ask. The socket hands a page this feed only when
//// the page is the owner's and was minted to operate
//// (`ui_socket.home_projects_capability`), and each read repeats the owner check
//// before it asks an actor (`ui_socket.projects_for`). A daemon that started no
//// project table has no feed at all, and its pages draw no section.
////
//// The board body is built here once, and the `projects.board` control command
//// uses the same function, so the two cannot drift apart.
////
//// ## Flow
////
//// `feed` → `boards` → `ticket_of` → `answered` → `closed` → `acted` → `proposal_for` → `made`, and `conversation_of` → `record_of` → `edited` → `files_of` → `file_of` → `placed`
////
//// 1. `feed` is the daemon's offer to a page, or nothing when there is no
////    project table.
//// 2. `boards` reads each running project's first page, building each body
////    with `board_body`.
//// 3. `ticket_of` reads one ticket, and `answered`, `closed` and `acted` record
////    an answer, a close, and a stop or a retry, all named by ids the page took
////    from a board it holds.
//// 4. `conversation_of`, `record_of`, `files_of` and `file_of` read what the
////    project page draws beside its board, and `edited` and `placed` change the
////    name, the instructions and a shared file's pin or existence.

import client/daemon/profiles
import client/daemon/project_book
import client/daemon/project_host
import client/daemon/project_places
import client/daemon/project_settings_wire
import client/daemon/project_shelf
import client/daemon/project_start
import client/daemon/project_verdict
import client/project_overrides
import client/project_proposal
import client/project_reactions
import client/project_records
import client/project_routines
import client/project_store
import core/json.{type JsonValue}
import gleam/bit_array
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import project/model as project_model
import session_view/project_held
import session_view/project_notebook
import session_view/project_reactions as shared
import storage/catalogue
import storage/project_files
import tools/project as tools
import web_view/creations
import web_view/projects

/// The most bytes of a shared file the page draws. A longer one says so.
const shown_bytes = 65_536

/// The most bytes of a project's name, as `projects.update` takes it.
const name_bytes = 256

/// The most bytes of a project's instructions, as `projects.update` takes them.
const instruction_bytes = 16_384

/// What the daemon reads and does for a page's projects.
pub type Feed {
  Feed(
    /// Every running project's first board page.
    boards: fn() -> projects.Read,
    /// One ticket of a project.
    ticket: fn(String, String) -> projects.TicketRead,
    /// An answer to a ticket's question, echoing the question's sequence number.
    answer: fn(String, String, Int, String) -> projects.Answer,
    /// A close of a ticket whose work the owner accepted.
    close: fn(String, String) -> projects.Closing,
    /// A stop of a ticket, which withdraws its mandate.
    stop: fn(String, String) -> projects.Acted,
    /// A request for a new worker on a stalled ticket.
    retry: fn(String, String) -> projects.Acted,
    /// A request that the check run again on the commit it already judged.
    recheck: fn(String, String) -> projects.Acted,
    /// A person's publish of a ticket's head: the host pushes its branch and
    /// opens a pull request. The commit it answers is dropped, since the page
    /// reads the ticket again for its pull request.
    publish: fn(String, String) -> projects.Acted,
    /// A landing of a ticket's head on a branch of the owner's repository. The
    /// page reads the branch from the ticket, so the answer drops it.
    land: fn(String, String) -> projects.Acted,
    /// The proposal for a folder the socket has already judged: what the table
    /// in `project_proposal` reads from the folder's own files. Nothing runs.
    propose: fn(String) -> projects.Proposal,
    /// A project for a folder the socket has already judged, with the check and
    /// setup the owner confirmed and the model profile they chose, or none for
    /// the `[roles]` default. A folder that has a project keeps it.
    create: fn(String, Option(String), Option(String), Option(String)) ->
      projects.Creation,
    /// A project's settings in force.
    settings: fn(String) -> projects.SettingsRead,
    /// A change to a project's own settings at the revision the page read, with
    /// the URL the page named when it turns publishing on.
    set_settings: fn(
      String,
      Int,
      List(#(String, Option(List(String)))),
      Option(String),
    ) -> projects.SettingsWrite,
    /// The owner's request as an explicit trigger, keyed by a request id.
    /// The owner's emoji on a message, or taking it back: the project, the
    /// target's word, the emoji and which of the two.
    react: fn(String, String, String, shared.Change) -> projects.PlaceWrite,
    post: fn(String, String, String) -> projects.Posted,
    /// A person's act on a project's rules: a mode, the triggers that want a
    /// label, a label, or a live verdict. Each is the control command of the
    /// same name, answered with its body.
    govern: fn(String, projects.Governance) -> projects.Governed,
    /// A page of what the owner and the router have said, the newest entries or
    /// the ones before a ledger line.
    conversation: fn(String, Option(Int)) -> projects.ConversationRead,
    /// The project's record: its name, instructions and revision.
    record: fn(String) -> projects.RecordRead,
    /// A change to the record at the revision the page read.
    edit: fn(String, Int, projects.Edit) -> projects.PlaceWrite,
    /// The archiving of a project, refused while a ticket is being worked.
    archive: fn(String) -> projects.PlaceWrite,
    /// The first page of the shared files.
    files: fn(String) -> projects.FilesRead,
    /// One shared file's contents, when they are text the page can draw.
    file: fn(String, String) -> projects.FileRead,
    /// A pin or an unpin of a shared file.
    pin: fn(String, String, projects.Pinning) -> projects.PlaceWrite,
    /// A removal of a shared file, which keeps its contents as an old version.
    remove: fn(String, String) -> projects.PlaceWrite,
  )
}

/// The feed over a daemon's project table, or nothing when the daemon started
/// none.
///
/// ## Examples
///
/// ```gleam
/// assert ui_projects.feed(None) == None
/// ```
pub fn feed(control: Option(project_start.Control)) -> Option(Feed) {
  option.map(control, fn(held) {
    Feed(
      boards: fn() { boards(held) },
      ticket: fn(project, ticket) { ticket_of(held, project, ticket) },
      answer: fn(project, ticket, seq, text) {
        answered(held, project, ticket, seq, text)
      },
      close: fn(project, ticket) { closed(held, project, ticket) },
      stop: fn(project, ticket) {
        acted(held, project, ticket, project_host.stop_ticket)
      },
      retry: fn(project, ticket) {
        acted(held, project, ticket, project_host.retry)
      },
      recheck: fn(project, ticket) {
        acted(held, project, ticket, project_host.recheck)
      },
      land: fn(project, ticket) {
        acted(held, project, ticket, fn(handle, ticket, by) {
          project_host.land(handle, ticket, by) |> result.replace(Nil)
        })
      },
      publish: fn(project, ticket) {
        acted(held, project, ticket, fn(handle, ticket, by) {
          project_host.publish(handle, ticket, by) |> result.replace(Nil)
        })
      },
      settings: fn(project) { settings_of(held, project) },
      set_settings: fn(project, revision, changes, publish_to) {
        settings_written(held, project, revision, changes, publish_to)
      },
      post: fn(project, request, text) { posted(held, project, request, text) },
      react: fn(project, target, emoji, change) {
        reacted(held, project, target, emoji, change)
      },
      govern: fn(project, request) { governed(held, project, request) },
      conversation: fn(project, before) {
        conversation_of(held, project, before)
      },
      record: fn(project) { record_of(held, project) },
      edit: fn(project, revision, edit) {
        edited(held, project, revision, edit)
      },
      archive: fn(project) { placed(held.places.archive(project)) },
      files: fn(project) { files_of(held, project) },
      file: fn(project, name) { file_of(held, project, name) },
      pin: fn(project, name, pinning) { pinned(held, project, name, pinning) },
      remove: fn(project, name) {
        shelved(project_shelf.removed(held.files, project, name))
      },
      propose: proposal_for,
      create: fn(workspace, check, setup, profile) {
        made(held, workspace, check, setup, profile)
      },
    )
  })
}

/// The `projects.board` reply body: the project, the ledger's newest sequence
/// number as `revision`, the page, the total, the tickets, the router's
/// queued replies, the newest routing decisions and, on the first page, the
/// daemon's Jev counts and the tickets that change the same files. The control command and the page read the same body.
///
/// ## Examples
///
/// ```gleam
/// // ui_projects.board_body("p1", shown)
/// ```
pub fn board_body(project: String, shown: project_host.Board) -> JsonValue {
  json.Object([
    #("project", json.String(project)),
    #("revision", json.Int(shown.revision)),
    #("page", json.Int(shown.page)),
    #("total", json.Int(shown.total)),
    #("tickets", json.Array(shown.tickets)),
    #("replies", json.Array(shown.replies)),
    #("held", json.Array(shown.held)),
    #("notes", json.Array(shown.notes)),
    #("proposals", json.Array(shown.proposals)),
    #("unrouted", json.Array(shown.unrouted)),
    #("would_have_done", json.Array(shown.would_have_done)),
    #("sources", json.Array(shown.sources)),
    #("decisions", json.Array(shown.decisions)),
    #("router", shown.router),
    #("jev", shown.jev),
    #("overlaps", shown.overlaps),
  ])
}

/// The `projects.conversation` reply body.
///
/// ## Examples
///
/// ```gleam
/// // ui_projects.conversation_body("p1", shown)
/// ```
pub fn conversation_body(
  project: String,
  shown: project_host.Conversation,
) -> JsonValue {
  json.Object([
    #("project", json.String(project)),
    #("revision", json.Int(shown.revision)),
    #("next", case shown.page.next {
      Some(seq) -> json.Int(seq)
      None -> json.Null
    }),
    #("entries", json.Array(shown.page.entries)),
  ])
}

/// Every running project and its first page. A project whose actor does not
/// answer is left out of this read, and the page keeps what it last drew for it.
fn boards(control: project_start.Control) -> projects.Read {
  project_book.all(control.book)
  |> list.filter_map(fn(handle) {
    project_host.board(handle, 0)
    |> result.map(fn(shown) {
      projects.Listed(
        id: handle.project,
        workspace: handle.workspace,
        name: name_of(control, handle.project),
        router_session: handle.router_session,
        board: board_body(handle.project, shown)
          |> with_reminders(handle, _)
          |> with_routines(handle, _),
      )
    })
  })
  |> projects.Heard
}

/// The board with the project's reminders on it. The control socket's board leaves
/// them out, because a frame is bounded and a project may hold two hundred.
fn with_reminders(handle: project_host.Handle, board: JsonValue) -> JsonValue {
  case board, project_host.reminders(handle) {
    json.Object(fields), Ok(found) ->
      json.Object(list.append(fields, [#("reminders", json.Array(found))]))
    _, _ -> board
  }
}

/// The board with the project's routines on it, for the reason `with_reminders`
/// gives, and without their programs, which the page asks for one at a time.
fn with_routines(handle: project_host.Handle, board: JsonValue) -> JsonValue {
  case board, project_host.routines(handle) {
    json.Object(fields), Ok(found) ->
      json.Object(
        list.append(fields, [
          #("routines", json.Array(list.map(found, project_routines.row))),
        ]),
      )
    _, _ -> board
  }
}

/// The name the owner gave a project, or empty when it has none or its record
/// cannot be read, in which case the page names it by its folder.
fn name_of(control: project_start.Control, project: String) -> String {
  case control.places.record(project) {
    Ok(json.Object(fields)) ->
      case list.key_find(fields, "name") {
        Ok(json.String(name)) -> name
        Ok(_) | Error(Nil) -> ""
      }
    Ok(_) | Error(_) -> ""
  }
}

/// One ticket, or why there is none.
fn ticket_of(
  control: project_start.Control,
  project: String,
  ticket: String,
) -> projects.TicketRead {
  case project_book.get(control.book, project) {
    Error(Nil) -> projects.TicketGone
    Ok(handle) ->
      case project_host.ticket(handle, ticket) {
        Ok(detail) -> projects.TicketHeard(detail)
        Error(Nil) -> projects.TicketGone
      }
  }
}

/// The actor's word on a close, as the page needs it: closed, or refused with
/// the code the control command would answer.
fn closed(
  control: project_start.Control,
  project: String,
  ticket: String,
) -> projects.Closing {
  case project_book.get(control.book, project) {
    Error(Nil) -> projects.NotClosed("not_found")
    Ok(handle) -> closing_of(project_host.close_ticket(handle, ticket, "owner"))
  }
}

/// The page's word for a close the actor judged. Silence is not a refusal: the
/// queued close may still commit, so a timeout is its own code and the page
/// says to read again.
///
/// ## Examples
///
/// ```gleam
/// assert ui_projects.closing_of(Error(project_host.not_answering))
///   == projects.NotClosed("unanswered")
/// ```
pub fn closing_of(settled: Result(Nil, String)) -> projects.Closing {
  case settled {
    Ok(Nil) -> projects.Closed
    Error(reason) if reason == project_host.not_answering ->
      projects.NotClosed("unanswered")
    Error(_) -> projects.NotClosed("bad_request")
  }
}

/// The actor's word on a stop, a retry, a recheck or a publish, which take the
/// same arguments and answer the same way, as the page needs it: done, or
/// refused with the code the control command would answer.
fn acted(
  control: project_start.Control,
  project: String,
  ticket: String,
  act: fn(project_host.Handle, String, String) -> Result(Nil, String),
) -> projects.Acted {
  case project_book.get(control.book, project) {
    Error(Nil) -> projects.Declined("not_found")
    Ok(handle) -> acted_of(act(handle, ticket, "owner"))
  }
}

/// The page's word for a stop or a retry the actor judged. Silence is not a
/// refusal: the queued act may still commit, so a timeout is its own code and
/// the page says to read again.
///
/// ## Examples
///
/// ```gleam
/// assert ui_projects.acted_of(Error(project_host.not_answering))
///   == projects.Declined("unanswered")
/// ```
pub fn acted_of(settled: Result(Nil, String)) -> projects.Acted {
  case settled {
    Ok(Nil) -> projects.Acted
    Error(reason) if reason == project_host.not_answering ->
      projects.Declined("unanswered")
    Error(_) -> projects.Declined("bad_request")
  }
}

/// The actor's word on an answer, as the page needs it: recorded, or refused
/// with the code the control command would answer, so a stale answer is
/// `conflict` on both surfaces.
fn answered(
  control: project_start.Control,
  project: String,
  ticket: String,
  seq: Int,
  text: String,
) -> projects.Answer {
  case project_book.get(control.book, project) {
    Error(Nil) -> projects.Refused("not_found")
    Ok(handle) ->
      answer_of(project_host.answer(handle, ticket, seq, text, "owner"))
  }
}

/// The page's word for an answer the actor judged. A timeout is its own code,
/// since the queued answer may still be recorded.
///
/// ## Examples
///
/// ```gleam
/// assert ui_projects.answer_of(Error(project_host.NotAccepted(project_host.not_answering)))
///   == projects.Refused("unanswered")
/// ```
pub fn answer_of(
  settled: Result(Nil, project_host.AnswerFailure),
) -> projects.Answer {
  case settled {
    Ok(Nil) -> projects.Recorded
    Error(project_host.NoSuchTicket) -> projects.Refused("not_found")
    Error(project_host.StaleQuestion) -> projects.Refused("conflict")
    Error(project_host.NotAccepted(reason:))
      if reason == project_host.not_answering
    -> projects.Refused("unanswered")
    Error(project_host.NotAccepted(..)) -> projects.Refused("bad_request")
  }
}

/// The proposal for a folder, as the `projects.propose` command words it for a
/// project's workspace. The folder was judged by the socket, which is the one
/// place that decides which folders the owner's page may name.
fn proposal_for(workspace: String) -> projects.Proposal {
  project_proposal.read(workspace)
  |> project_proposal.propose
  |> project_settings_wire.proposals_json("", _)
  |> projects.Proposed
}

/// The project for a folder, and then the settings the owner confirmed. A folder
/// that already has a running project is reported as it is, with nothing made
/// and nothing written, because the commands the owner confirmed were proposed
/// for a new project and must not replace the ones a project already holds.
/// A folder whose project is archived is reported the same way, since the
/// control answers it without starting it.
/// Otherwise the two are separate writes, as they are for `loom project init`,
/// so the project is reported as made when its settings were refused, with the
/// daemon's words. The name is the folder's, which is what the catalogue lists
/// the project by.
fn made(
  control: project_start.Control,
  workspace: String,
  check: Option(String),
  setup: Option(String),
  profile: Option(String),
) -> projects.Creation {
  let held =
    list.find(project_book.all(control.book), fn(handle) {
      handle.workspace == workspace
    })

  // A running project for the folder is reported and left alone; any other
  // folder is made, and only then are its confirmed commands stored.
  case held {
    Ok(handle) -> projects.Existing(handle.project)
    Error(Nil) ->
      // The control makes the project, or refuses in its own words.
      case control.create(workspace, creations.folder(workspace), profile) {
        Error(project_start.NotMade(words:)) -> projects.MakeFailed(words)
        Error(project_start.ProfileRefused(refusal:)) ->
          projects.MakeFailed(profiles.refusal_message(refusal))
        Ok(created) ->
          case created.state {
            catalogue.ProjectArchived -> projects.Archived(created.project)

            // A project on another profile was there already, though its actor
            // was not running, so nothing the owner confirmed is written to it.
            catalogue.ProjectActive if created.profile != profile ->
              projects.Existing(created.project)
            catalogue.ProjectActive ->
              projects.Made(
                project: created.project,
                settled: settled(control, created.project, check, setup),
              )
          }
      }
  }
}

/// Stores the confirmed commands for a project that now exists. Nothing
/// confirmed stores nothing. The revision is the one read just now, and a write
/// that finds it moved is refused as stale and reported in words.
fn settled(
  control: project_start.Control,
  project: String,
  check: Option(String),
  setup: Option(String),
) -> projects.Settled {
  let wanted =
    list.filter_map(
      [
        #(project_overrides.CheckKey, check),
        #(project_overrides.SetupKey, setup),
      ],
      fn(each) {
        option.to_result(each.1, Nil)
        |> result.map(fn(text) { #(each.0, text) })
      },
    )

  // Each command is checked by the rules the file is checked by, so the words
  // of a refusal are the file's.
  case
    list.try_map(wanted, fn(each) {
      project_overrides.parse(each.0, [each.1])
      |> result.map(project_overrides.Hold)
    })
  {
    Error(words) -> projects.SettingsRefused(words)
    Ok([]) -> projects.SettingsHeld
    Ok(changes) ->
      case store(control, project, changes) {
        Ok(Nil) -> projects.SettingsHeld
        Error(words) -> projects.SettingsRefused(words)
      }
  }
}

/// The write of the changes at the revision the project has now.
fn store(
  control: project_start.Control,
  project: String,
  changes: List(project_overrides.Change),
) -> Result(Nil, String) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.replace_error("the project is not running"),
  )
  use read <- result.try(project_host.settings(handle))
  project_host.change_settings(handle, read.revision, changes, None, "owner")
  |> result.map(fn(_) { Nil })
  |> result.map_error(fn(failure) {
    case failure {
      project_host.StaleSettings ->
        "the settings changed while the project was being made"
      project_host.RefusedSettings(words:) -> words
    }
  })
}

/// The settings in force, as `projects.settings` replies them.
fn settings_of(
  control: project_start.Control,
  project: String,
) -> projects.SettingsRead {
  let read = {
    use handle <- result.try(
      project_book.get(control.book, project) |> result.replace_error(Nil),
    )
    project_host.settings(handle) |> result.replace_error(Nil)
  }

  // The read answers with the daemon's body, or says it could not read.
  case read {
    Ok(view) ->
      projects.SettingsHeard(project_settings_wire.view_json(project, view))
    Error(Nil) -> projects.SettingsUnread
  }
}

/// A change to the project's own settings, as `projects.set_settings` takes it:
/// each value is checked by the rules the file is checked by, a stale revision
/// is `conflict`, and turning publishing on without naming its URL is refused
/// with the sentence that states the URL. A key with no words is given back to
/// `loom.toml`.
fn settings_written(
  control: project_start.Control,
  project: String,
  revision: Int,
  changes: List(#(String, Option(List(String)))),
  publish_to: Option(String),
) -> projects.SettingsWrite {
  case project_book.get(control.book, project) {
    Error(Nil) ->
      projects.SettingsDeclined("not_found", "That project is gone.")
    Ok(handle) ->
      case list.try_map(changes, setting_change) {
        Error(words) -> projects.SettingsDeclined("bad_request", words)
        Ok(parsed) ->
          case
            project_host.change_settings(
              handle,
              revision,
              parsed,
              publish_to,
              "owner",
            )
          {
            Ok(view) ->
              projects.SettingsStored(project_settings_wire.view_json(
                project,
                view,
              ))
            Error(project_host.StaleSettings) ->
              projects.SettingsDeclined(
                "conflict",
                "The settings changed since you read them. They are read again.",
              )
            Error(project_host.RefusedSettings(words:)) ->
              projects.SettingsDeclined("bad_request", words)
          }
      }
  }
}

/// One requested change as the settings code takes it, checked by the file's
/// own rules so the refusal is the file's.
fn setting_change(
  change: #(String, Option(List(String))),
) -> Result(project_overrides.Change, String) {
  use key <- result.try(project_overrides.key_from_word(change.0))

  // No words is a release, and words must pass the file's rules.
  case change.1 {
    None -> Ok(project_overrides.Release(key))
    Some(words) ->
      project_overrides.parse(key, words) |> result.map(project_overrides.Hold)
  }
}

/// A person's act on a project's rules. Each arm is the actor call the control
/// command of the same name makes, with the same refusals in the actor's words,
/// so the page and the terminal cannot disagree about what `auto` needs. A
/// verdict is the live lane on the model that routes the project, which is the
/// only lane that unlocks `auto`; it answers at once with the run started.
fn governed(
  control: project_start.Control,
  project: String,
  request: projects.Governance,
) -> projects.Governed {
  case project_book.get(control.book, project) {
    Error(Nil) -> projects.GovernDeclined("not_found", "That project is gone.")
    Ok(handle) ->
      case request {
        projects.SetMode(rule:, mode:) ->
          case mode_of(mode) {
            Error(words) -> projects.GovernDeclined("bad_request", words)
            Ok(parsed) ->
              project_host.set_mode(handle, rule, parsed, "owner")
              |> told(
                json.Object([
                  #("rule", json.String(rule)),
                  #("mode", json.String(mode)),
                ]),
              )
          }
        projects.ReadLabels(rule:) ->
          project_host.labels(handle, rule, 20) |> shown
        projects.Label(trigger:, judgement:) ->
          case judgement {
            "accept" ->
              project_host.label(
                handle,
                trigger,
                project_model.ShouldAccept,
                "owner",
              )
              |> told(json.Object([#("trigger", json.String(trigger))]))
            "reject" ->
              project_host.label(
                handle,
                trigger,
                project_model.ShouldNotAccept,
                "owner",
              )
              |> told(json.Object([#("trigger", json.String(trigger))]))
            _ ->
              projects.GovernDeclined(
                "bad_request",
                "a label is accept or reject",
              )
          }
        projects.SettleReply(key:, ruling:) ->
          project_host.settle_reply(
            handle,
            key,
            case ruling {
              project_held.Send -> project_records.SendReply
              project_held.Discard -> project_records.DiscardReply
            },
            "owner",
          )
          |> told(json.Object([#("key", json.String(key))]))
        projects.SettleProposal(id:, ruling:) ->
          project_host.settle_proposal(
            handle,
            id,
            case ruling {
              project_notebook.Approve -> project_records.Approve
              project_notebook.Decline -> project_records.Decline
            },
            "owner",
          )
          |> told(json.Object([#("proposal", json.String(id))]))
        projects.DropNote(id:) ->
          project_host.forget_note(handle, id, "owner")
          |> told(json.Object([#("note", json.String(id))]))
        projects.DropReminder(id:) ->
          project_host.owners_reminder(handle, tools.DropReminder(id))
          |> result.replace(Nil)
          |> told(json.Object([#("reminder", json.String(id))]))
        projects.ReadRoutine(id:) ->
          project_host.routines(handle)
          |> result.try(fn(all) {
            project_routines.find(all, id)
            |> result.replace_error("That routine is gone.")
          })
          |> result.map(project_routines.whole)
          |> shown
        projects.SettleRoutine(id:, ruling:) ->
          project_host.settle_routine(
            handle,
            id,
            case ruling {
              project_notebook.Approve -> project_records.Approve
              project_notebook.Decline -> project_records.Decline
            },
            "owner",
          )
          |> told(json.Object([#("routine", json.String(id))]))
        projects.DropRoutine(id:) ->
          project_host.drop_routine(handle, id, "owner")
          |> told(json.Object([#("routine", json.String(id))]))
        projects.Verdict(rule:) ->
          case
            project_verdict.lane_of(Some("live"), None, control.jev, fn() {
              control.judge(project)
            })
          {
            Error(words) -> projects.GovernDeclined("bad_request", words)
            Ok(lane) ->
              project_host.run_verdict(handle, rule, lane, "owner") |> shown
          }
      }
  }
}

/// The four words of a mode, or the sentence that lists them.
fn mode_of(word: String) -> Result(project_model.Mode, String) {
  case word {
    "off" -> Ok(project_model.Off)
    "observe" -> Ok(project_model.Observe)
    "auto" -> Ok(project_model.Auto)
    "limited" -> Ok(project_model.Limited)
    _ -> Error("a mode is off, observe, auto or limited")
  }
}

/// An actor's answer that carries a body.
fn shown(answer: Result(JsonValue, String)) -> projects.Governed {
  case answer {
    Ok(body) -> projects.Governed(body)
    Error(words) -> projects.GovernDeclined("bad_request", words)
  }
}

/// An actor's answer that carries none, given the body to say it was done.
fn told(answer: Result(Nil, String), body: JsonValue) -> projects.Governed {
  case answer {
    Ok(Nil) -> projects.Governed(body)
    Error(words) -> projects.GovernDeclined("bad_request", words)
  }
}

/// A page of the conversation, as `projects.conversation` replies it. A project
/// that is gone or whose actor does not answer is unread, and the page keeps
/// what it held.
fn conversation_of(
  control: project_start.Control,
  project: String,
  before: Option(Int),
) -> projects.ConversationRead {
  let read = {
    use handle <- result.try(project_book.get(control.book, project))
    project_host.conversation(handle, before) |> result.replace_error(Nil)
  }

  // The body is the control command's own.
  case read {
    Ok(shown) -> projects.ConversationHeard(conversation_body(project, shown))
    Error(Nil) -> projects.ConversationUnread
  }
}

/// The project's record, as `projects.get` replies it.
fn record_of(
  control: project_start.Control,
  project: String,
) -> projects.RecordRead {
  case control.places.record(project) {
    Ok(body) -> projects.RecordHeard(body)
    Error(_) -> projects.RecordUnread
  }
}

/// A change of the record's name or instructions, which leaves the other
/// members as they are.
fn edited(
  control: project_start.Control,
  project: String,
  revision: Int,
  edit: projects.Edit,
) -> projects.PlaceWrite {
  // Each edit changes one field and leaves the other as the record has it.
  let change = case edit {
    projects.Rename(name:) ->
      project_places.Change(
        revision:,
        name: Some(name),
        description: None,
        instructions: None,
        routing_note: None,
      )
    projects.Instruct(instructions:) ->
      project_places.Change(
        revision:,
        name: None,
        description: None,
        instructions: Some(instructions),
        routing_note: None,
      )
  }

  // The limits the control command holds are the wire's, so a page that sends
  // more is refused here rather than written.
  case within_limits(edit) {
    Ok(Nil) -> placed(control.places.update(project, change))
    Error(words) -> projects.NotWritten(words)
  }
}

/// The wire's bounds on a name and on instructions (`projects.update`).
fn within_limits(edit: projects.Edit) -> Result(Nil, String) {
  case edit {
    projects.Rename(name:) ->
      case string.byte_size(name) <= name_bytes {
        True -> Ok(Nil)
        False -> Error("A name is at most 256 bytes.")
      }
    projects.Instruct(instructions:) ->
      case string.byte_size(instructions) <= instruction_bytes {
        True -> Ok(Nil)
        False -> Error("Instructions are at most 16384 bytes.")
      }
  }
}

/// The word for what a change to the project did.
fn placed(
  answer: Result(JsonValue, project_places.Refusal),
) -> projects.PlaceWrite {
  case answer {
    Ok(_) -> projects.Written
    Error(project_places.InWords(words:, ..)) -> projects.NotWritten(words)
    Error(project_places.Coded(code:)) ->
      projects.NotWritten("The daemon refused: " <> code <> ".")
  }
}

/// The first page of the files, as `projects.files` replies it.
fn files_of(
  control: project_start.Control,
  project: String,
) -> projects.FilesRead {
  case project_shelf.listed(control.files, project, "") {
    Ok(body) -> projects.FilesHeard(body)
    Error(_) -> projects.FilesUnread
  }
}

/// One file's contents, when they are text of a size a page can draw.
fn file_of(
  control: project_start.Control,
  project: String,
  name: String,
) -> projects.FileRead {
  let found = {
    use version <- result.try(project_store.find(
      control.files.store,
      project,
      name,
    ))
    project_store.read(control.files.store, project, version, shown_bytes)
  }

  // Only text can be drawn; every other answer is said in words.
  case found {
    Ok(bytes) ->
      case bit_array.to_string(bytes) {
        Ok(text) -> projects.FileText(text)
        Error(Nil) ->
          projects.FileUnshown(
            "This file is not text, so it is not drawn here.",
          )
      }
    Error(project_store.NotFound) -> projects.FileGone
    Error(project_store.Refused(words:))
    | Error(project_store.Failed(words:)) -> projects.FileUnshown(words)
  }
}

/// A pin or an unpin.
fn pinned(
  control: project_start.Control,
  project: String,
  name: String,
  pinning: projects.Pinning,
) -> projects.PlaceWrite {
  // The page's pinning, in the shelf's own words.
  let pin = case pinning {
    projects.Pinned -> project_files.Pinned
    projects.Unpinned -> project_files.Unpinned
  }

  shelved(project_shelf.pinned(control.files, project, name, pin))
}

/// The word for what a change to the shared files did.
fn shelved(
  answer: Result(JsonValue, project_shelf.Refusal),
) -> projects.PlaceWrite {
  case answer {
    Ok(_) -> projects.Written
    Error(refusal) -> projects.NotWritten(refusal.words)
  }
}

/// The page's word for a press, in the host's.
fn host_change(change: shared.Change) -> project_reactions.Change {
  case change {
    shared.Add -> project_reactions.Add
    shared.Remove -> project_reactions.Remove
  }
}

/// The owner's mark on a message. The host judges the target and the emoji, and
/// its refusal is said in its words.
fn reacted(
  control: project_start.Control,
  project: String,
  target: String,
  emoji: String,
  change: shared.Change,
) -> projects.PlaceWrite {
  // A project the daemon does not run holds no table to write.
  let written = case project_book.get(control.book, project) {
    Error(Nil) -> Error("That project is not running.")
    Ok(handle) -> project_host.react(handle, target, emoji, host_change(change))
  }

  // The page draws what was done from this answer alone.
  case written {
    Ok(Nil) -> projects.Written
    Error(words) -> projects.NotWritten(words)
  }
}

/// The owner's request from the composer, recorded as an explicit trigger. The
/// request id is the idempotency key, so a repeat of one is `Reposted`.
fn posted(
  control: project_start.Control,
  project: String,
  request: String,
  text: String,
) -> projects.Posted {
  case project_book.get(control.book, project) {
    Error(Nil) -> projects.NotPosted("not_found")
    Ok(handle) ->
      case project_host.post(handle, request, text) {
        Ok(project_host.Posted(trigger)) -> projects.Posted(trigger)
        Ok(project_host.Repeated(trigger)) -> projects.Reposted(trigger)
        Error(_) -> projects.NotPosted("bad_request")
      }
  }
}
