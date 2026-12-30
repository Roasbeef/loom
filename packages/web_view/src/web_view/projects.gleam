//// What the daemon tells the owner's home about its projects
//// (protocol-change/106, the addendum on the web view).
////
//// The home page's Projects section and its ticket page are fed by three reads
//// the daemon runs for the owner: the boards of every project, one ticket, and
//// the answer to a ticket's question. This module is the vocabulary of those
//// reads and nothing else. It holds the daemon's JSON as the daemon sent it,
//// because decoding it, ordering it and wording it belong to
//// `session_view/project_board`, which the terminal uses too, so the two
//// surfaces cannot disagree about what a ticket says or which comes first.
////
//// Every string inside the JSON is external text. It is decoded once, through
//// `session_view/project_board`, which makes it safe to draw, and a view draws
//// it as a text node only.
////
//// ## Examples
////
//// ```gleam
//// let none = projects.Heard([])
//// ```

import core/json.{type JsonValue}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import session_view/project_board
import session_view/project_held
import session_view/project_notebook
import session_view/text_hygiene
import web_view/creations

/// The result of reading every project's board.
pub type Read {
  /// The daemon answered, with one entry for each project it holds. A daemon
  /// with no project answers an empty list, which is not the same as a daemon
  /// that did not answer.
  Heard(
    /// The projects, in the daemon's order.
    projects: List(Listed),
  )

  /// The daemon did not answer in time, or the page may not ask. The page keeps
  /// what it last drew.
  Unread
}

/// One project and its first board page, as the daemon sent them.
pub type Listed {
  Listed(
    /// The project's id, which a command names.
    id: String,
    /// The workspace the project is bound to.
    workspace: String,
    /// The name the owner gave the project, or empty when it has none or the
    /// record could not be read.
    name: String,
    /// The router's session, which the project page opens.
    router_session: String,
    /// The `projects.board` reply, to be decoded by
    /// `session_view/project_board.decode_board`.
    board: JsonValue,
  )
}

/// The result of reading one ticket.
pub type TicketRead {
  /// The daemon sent the ticket, to be decoded by
  /// `session_view/project_board.decode_detail`.
  TicketHeard(
    /// The `projects.ticket` reply.
    detail: JsonValue,
  )

  /// The project holds no such ticket.
  TicketGone

  /// The daemon did not answer in time.
  TicketUnread
}

/// What the daemon said to an answer.
pub type Answer {
  /// The answer was recorded.
  Recorded

  /// The daemon refused it. The code is the daemon's, such as `conflict` for an
  /// answer to a question that has since changed; the page words it with
  /// `session_view/project_board.answer_refusal_words`.
  Refused(
    /// The daemon's error code.
    code: String,
  )
}

/// What the daemon said to a close.
pub type Closing {
  /// The ticket was closed, and its mandate stands.
  Closed

  /// The daemon refused it. The code is the daemon's, such as `bad_request` for
  /// a ticket that already ended or that a person stopped.
  NotClosed(
    /// The daemon's error code.
    code: String,
  )
}

/// What the daemon said to a stop or a retry of a ticket, the two acts a ticket
/// thread offers that have no other outcome than done or refused.
pub type Acted {
  /// The daemon recorded the act.
  Acted

  /// The daemon refused it. The code is the daemon's, such as `bad_request` for
  /// a ticket that has already ended; the page words it with
  /// `web_view/ticket_rule.refusal_words`.
  Declined(
    /// The daemon's error code.
    code: String,
  )
}

/// What the daemon said to a request to propose settings for a folder. The
/// proposal reads at most a dozen named files in the folder and runs nothing.
pub type Proposal {
  /// The daemon read the folder. The body is the `projects.propose` reply, to be
  /// decoded by `session_view/project_settings_view.decode_proposed`.
  Proposed(
    /// The reply, as the daemon sent it.
    body: JsonValue,
  )

  /// The daemon would not read the folder. The reason is the one a new session's
  /// folder gets, so the page words it the same way.
  ProposalRefused(
    /// Why, in the fixed vocabulary of `creations`.
    reason: creations.Reason,
  )
}

/// What the daemon said to a request to create a project.
pub type Creation {
  /// The project exists. A workspace that already had one keeps it, so this is
  /// also the answer for a repeat.
  Made(
    /// The project's id.
    project: String,
    /// What became of the settings the owner confirmed.
    settled: Settled,
  )

  /// The folder already has a project. Nothing was made and nothing was
  /// written to it, so the settings the owner confirmed were not stored.
  Existing(
    /// The project's id.
    project: String,
  )

  /// The folder's project is archived. It was not started and nothing was
  /// written to it.
  Archived(
    /// The project's id.
    project: String,
  )

  /// The folder was refused before anything was made.
  NotMade(
    /// Why, in the fixed vocabulary of `creations`.
    reason: creations.Reason,
  )

  /// The daemon refused to make the project and said why in its own words.
  MakeFailed(
    /// The daemon's sentence. It is drawn as a text node.
    words: String,
  )
}

/// What became of the check and setup the owner confirmed when a project was
/// made. They are two writes, so the second can fail after the first succeeded.
pub type Settled {
  /// The settings were stored, or the owner confirmed none.
  SettingsHeld

  /// The project exists and its settings were not stored. Nothing is rolled
  /// back, because a project with no check is a valid project.
  SettingsRefused(
    /// The daemon's sentence about the refusal.
    words: String,
  )
}

/// What the daemon said to a read of a project's settings.
pub type SettingsRead {
  /// The `projects.settings` reply, to be decoded by
  /// `session_view/project_settings_view.decode_settings`.
  SettingsHeard(
    /// The reply, as the daemon sent it.
    body: JsonValue,
  )

  /// The daemon did not answer, or the page may not ask. The page keeps what it
  /// drew.
  SettingsUnread
}

/// What the daemon said to a write of a project's settings.
pub type SettingsWrite {
  /// The settings were stored. The body is the reply, the settings now in
  /// force, as `SettingsHeard` carries them.
  SettingsStored(
    /// The reply, as the daemon sent it.
    body: JsonValue,
  )

  /// The daemon refused the write, in its own sentence. A stale revision is the
  /// code `conflict`, and the page reads the settings again.
  SettingsDeclined(
    /// The daemon's error code.
    code: String,
    /// The daemon's sentence, drawn as a text node.
    words: String,
  )
}

/// What a person asks of a project's rules, as one of four requests the
/// governance capability takes. Each names a rule or a trigger the page took
/// from a board it holds, never text typed into a box.
pub type Governance {
  /// Set a rule's mode: `off`, `observe` or `auto`. The daemon refuses `auto`
  /// for a rule with no current passing live verdict, in a sentence.
  SetMode(
    /// The rule.
    rule: String,
    /// The mode word.
    mode: String,
  )

  /// Read the recorded triggers of a rule that want a label.
  ReadLabels(
    /// The rule.
    rule: String,
  )

  /// Judge one recorded trigger: `accept` or `reject`.
  Label(
    /// The trigger's id.
    trigger: String,
    /// The judgement word.
    judgement: String,
  )

  /// Rule on a reply the router wrote to somebody outside the project: post it
  /// under the owner's account, or drop it.
  SettleReply(
    /// The key the board gave it.
    key: String,
    /// The owner's word.
    ruling: project_held.Ruling,
  )

  /// Rule on a setting the router proposed.
  SettleProposal(
    /// The id the board gave it.
    id: String,
    /// The owner's word.
    ruling: project_notebook.Ruling,
  )

  /// Drop one of the router's notes.
  DropNote(
    /// The id the board gave it.
    id: String,
  )

  /// Take back a reminder, whoever set it.
  DropReminder(
    /// The id the board gave it.
    id: String,
  )

  /// Read one routine with its program, which is how the page comes to offer an
  /// approval.
  ReadRoutine(
    /// The id the board gave it.
    id: String,
  )

  /// Rule on a routine that waits or has stopped.
  SettleRoutine(
    /// The id the board gave it.
    id: String,
    /// The owner's word.
    ruling: project_notebook.Ruling,
  )

  /// Remove a routine, whoever asked for it.
  DropRoutine(
    /// The id the board gave it.
    id: String,
  )

  /// Run a live verdict for a rule. It spends model calls, about three for each
  /// labelled trigger, which the page's confirmation states before this is sent.
  Verdict(
    /// The rule.
    rule: String,
  )
}

/// What the daemon said to a `Governance` request.
pub type Governed {
  /// The daemon did it. The body is its reply, to be read by the decoder for the
  /// request that asked.
  Governed(
    /// The reply, as the daemon sent it.
    body: JsonValue,
  )

  /// The daemon refused, in its own sentence. It is shown as it came, because
  /// it says what is missing, such as the labels a verdict needs.
  GovernDeclined(
    /// The daemon's error code.
    code: String,
    /// The daemon's sentence, drawn as a text node.
    words: String,
  )
}

/// What the daemon said to a read of a page of a project's conversation.
pub type ConversationRead {
  /// The `projects.conversation` reply, to be decoded by
  /// `session_view/project_conversation.decode`.
  ConversationHeard(
    /// The reply, as the daemon sent it.
    body: JsonValue,
  )

  /// The daemon did not answer, or the page may not ask.
  ConversationUnread
}

/// What the daemon said to a read of a project's record.
pub type RecordRead {
  /// The `projects.get` reply.
  RecordHeard(
    /// The reply, as the daemon sent it.
    body: JsonValue,
  )

  /// The daemon did not answer, or the page may not ask.
  RecordUnread
}

/// What the daemon said to a read of a project's shared files.
pub type FilesRead {
  /// The `projects.files` reply for the first page.
  FilesHeard(
    /// The reply, as the daemon sent it.
    body: JsonValue,
  )

  /// The daemon did not answer, or the page may not ask.
  FilesUnread
}

/// What the daemon said to a read of one shared file's contents.
pub type FileRead {
  /// The file is text. It is a thread's words as often as the owner's, so it is
  /// drawn as untrusted.
  FileText(
    /// The contents.
    text: String,
  )

  /// The file is not text, or is too large for the page to draw.
  FileUnshown(
    /// The daemon's sentence about why.
    words: String,
  )

  /// There is no such file any more.
  FileGone
}

/// Whether a shared file is pinned, or what a pin control asks for.
pub type Pinning {
  /// The owner pinned it, so every thread is told its name.
  Pinned

  /// It is not pinned.
  Unpinned
}

/// What the owner changes of a project's record.
pub type Edit {
  /// Gives the project a name.
  Rename(
    /// The new name.
    name: String,
  )

  /// Replaces the instructions every thread is given.
  Instruct(
    /// The new instructions, empty to clear them.
    instructions: String,
  )
}

/// What the daemon said to a change of a project's record or files.
pub type PlaceWrite {
  /// It was done.
  Written

  /// The daemon refused, in words.
  NotWritten(
    /// The daemon's sentence, drawn as a text node.
    words: String,
  )
}

/// What the daemon said to a request posted from the composer.
pub type Posted {
  /// The request was recorded as an explicit trigger.
  Posted(
    /// The trigger's id.
    trigger: String,
  )

  /// This request id was posted before, so nothing changed.
  Reposted(
    /// The trigger's id.
    trigger: String,
  )

  /// The daemon refused the post. The code is the daemon's, such as
  /// `not_found` for a project that is gone.
  NotPosted(
    /// The daemon's error code.
    code: String,
  )
}

/// A project as the page holds it: its id, its workspace, and its board once
/// the reply decoded.
pub type Loaded {
  Loaded(
    /// The project's id.
    id: String,
    /// The workspace the project is bound to.
    workspace: String,
    /// The owner's name for the project, safe to draw, or empty.
    name: String,
    /// The router's session id, which the project page opens.
    router_session: String,
    /// The decoded board, or none when the reply could not be decoded. A project
    /// with no board is drawn as one line that says so, and not as a healthy one.
    board: Option(project_board.Board),
  )
}

/// Decodes the daemon's answer for the page. A board that does not decode is
/// kept as a project with no board, so it is shown as unreadable and not left
/// out as though it were healthy.
///
/// ## Examples
///
/// ```gleam
/// assert projects.decode([]) == []
/// ```
pub fn decode(listed: List(Listed)) -> List(Loaded) {
  list.map(listed, fn(each) {
    Loaded(
      id: each.id,
      workspace: each.workspace,
      name: text_hygiene.single_line(each.name),
      router_session: each.router_session,
      board: project_board.decode_board(each.board) |> option.from_result,
    )
  })
}

/// What a project is called: the owner's name for it, or its folder's when it
/// has none.
///
/// ## Examples
///
/// ```gleam
/// // projects.title(loaded)
/// ```
pub fn title(loaded: Loaded) -> String {
  case loaded.name {
    "" -> folder_name(loaded.workspace)
    name -> name
  }
}

/// The last folder of a workspace path. A path with no folder in it is given as
/// it is.
///
/// ## Examples
///
/// ```gleam
/// assert projects.folder_name("/src/loom/") == "loom"
/// ```
pub fn folder_name(path: String) -> String {
  case
    list.last(list.filter(string.split(path, "/"), fn(each) { each != "" }))
  {
    Ok(name) -> name
    Error(Nil) -> path
  }
}

/// The ticket of a loaded project, when the page holds one by that id.
///
/// ## Examples
///
/// ```gleam
/// assert projects.find([], "p1", "t-a") == Error(Nil)
/// ```
pub fn find(
  held: List(Loaded),
  project: String,
  ticket: String,
) -> Result(project_board.Ticket, Nil) {
  use loaded <- result.try(list.find(held, fn(each) { each.id == project }))

  // A project whose board did not decode holds no ticket the page could name.
  case loaded.board {
    Some(board) -> list.find(board.tickets, fn(each) { each.id == ticket })
    None -> Error(Nil)
  }
}
