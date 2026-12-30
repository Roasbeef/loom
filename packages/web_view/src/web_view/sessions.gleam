//// The sessions a page's principal may see, as the operator's session
//// sidebar lists them: what the daemon's catalogue says about each, and how they are
//// grouped and ordered for a reader.
////
//// The list is the catalogue's and not the session's. The daemon reads it
//// through the same authorized read a terminal's session picker uses, with
//// the page's own credential digest, so a member sees only the sessions they
//// hold a membership in and a revoked credential sees none
//// (`client/daemon/ui_socket`, `manager.authorized_page`). Every field here
//// was written by the owner or the host when the session was created, and
//// none by a session's agent, so a name is drawn as a text node and needs no
//// stricter handling than the heading's own.
////
//// The list itself is read-only. A page is bound to one session by its key,
//// so opening another is a navigation to a new page, which only an operator's
//// page may ask for (protocol-change/051, the addendum on switching
//// sessions). This module holds the two types that request and its answer
//// are made of, `Answer` and `Reason`, with the fixed words for each refusal.
////
//// Grouping and ordering are a pure function of the entries, so a test can
//// state them without a page: `grouped` orders the projects
//// alphabetically by directory name, whatever session is on screen, and orders
//// the sessions of a project newest first. A project is the repository a
//// workspace belongs to, which the daemon derives from the filesystem once per
//// workspace (`client/daemon/ui_project`): the sessions of every worktree of
//// one repository share a group, headed by the repository's directory name
//// (`titles`). Recency is the catalogue's
//// creation time, which is all the catalogue records. The home page also shows
//// what each running session is doing (`Activity`), which the catalogue does
//// not record: the daemon asks the sessions themselves, off the page's runtime,
//// and hands over one state word for each.

import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option}
import gleam/order
import gleam/result
import gleam/string

/// The most sessions a page lists: the catalogue's first page, which is
/// its `page_limit`. A principal with more sees the first hundred by
/// identity, and the list says nothing of the rest.
pub const listed_limit = 100

/// The most running sessions one activity read names. It is the daemon's own
/// bound on `sessions.activity` (protocol-change/050): each answer is one
/// row of at most 2,400 bytes under one 2,000 ms deadline, and the reply holds
/// 24. A principal with more running sessions than this sees the activity of
/// the first ones in the order the page draws them, and the rest show only
/// that they are resident.
pub const activity_limit = 24

/// Whether a session has a running process behind it, which is the one live
/// fact the catalogue read carries.
pub type Residency {
  /// The daemon holds the session open, or is opening or closing it.
  Live

  /// The session is on disk, nothing runs it, and the daemon would open it on
  /// an operator's request.
  Saved

  /// The session is on disk, nothing runs it, and the daemon will not open it
  /// from a page: its creation was never reconciled, or recovery stopped it
  /// and needs the owner. A row for it is text at every ceiling and says
  /// "needs attention" with a fixed title, and the owner's fresh home draws
  /// Archive and Delete on it. An unreconciled creation holds no registry slot,
  /// so the registry takes both; a recovery that stopped does hold one, and the
  /// registry refuses it as busy.
  Blocked

  /// A creation whose start failed (protocol-change/093). It is a `Blocked`
  /// that the daemon can say more about: nothing runs it, a page cannot open
  /// it, and the owner may delete it, but the row also carries `reason`, the one
  /// cleaned line of at most 512 bytes the daemon kept for the failure. It is
  /// text a host or a configuration wrote, so a page draws it as a text node
  /// and nowhere else: never an attribute, a class, a key or a title.
  FailedStart(
    /// Why the start failed.
    reason: String,
  )

  /// The session is stopped, as a saved one is, and the daemon is handing it to
  /// the orchestrator `to` (protocol-change/078, phase 5). It is the one
  /// owner's until the move ends, but this daemon will not open, archive or
  /// delete it meanwhile, so a row for it is text that says where it is going.
  /// The daemon reads it as a saved session with a move in flight, and
  /// `client/daemon/ui_socket.with_moves` reads the two together, so no row can
  /// offer a resume the daemon would refuse. A session that has moved is not an
  /// entry at all: its new owner lists it (protocol-change/085).
  Moving(
    /// The destination's name in the daemon's `[orchestrators.<name>]` table.
    /// It is the operator's own configuration, drawn as a text node.
    to: String,
  )
}

/// One session in the sidebar.
pub type Entry {
  Entry(
    /// The canonical session identity. It marks the session on screen and
    /// names an unnamed session by its first eight characters; it is never
    /// an attribute of the page.
    id: String,
    /// The session's display name, which may be empty.
    name: String,
    /// The canonical working directory the session runs in.
    workspace: String,
    /// Creation time in Unix milliseconds.
    created_at: Int,
    /// Whether a process runs the session.
    residency: Residency,
    /// The first line of the first prompt a person sent the session, at most
    /// 60 characters, which the daemon derived once and never changes
    /// (protocol-change/067). It is a person's own words, so a page draws it as
    /// a text node and nowhere else: never an attribute, a class, a key or a
    /// title. A session with no prompt, or one older than the field, has none.
    subtitle: Option(String),
    /// The role the page's principal holds in this session, as the daemon's
    /// membership says. A member is an operator or an observer of each session
    /// it was invited to; the owner holds none, because it owns every session,
    /// and a read that finds no membership leaves it `None`. It is never
    /// something the page sent: the home's read fills it from the catalogue
    /// beside the session list.
    role: Option(Role),
    /// The root of the repository the session's workspace belongs to, as the
    /// daemon found it: the main repository's own directory for a git
    /// worktree, and the workspace itself for a plain checkout. `None` for a
    /// workspace that is no repository, or whose `.git` the daemon could not
    /// follow, which is then its own project. It is a path the host wrote, not
    /// text a session wrote, so it is drawn as a text node and, whole, as a
    /// `title`. The daemon derives it once per workspace and the page never
    /// asks the filesystem.
    project: Option(String),
    /// The executor the session's workspace is registered on
    /// (protocol-change/078), or `None` for a session in a directory on the
    /// daemon's own host. For a remote session `workspace` is the registered
    /// name and not a path, so the page draws the two together and never
    /// treats the name as a directory: it has no project and no worktree, and
    /// it is no workspace a "New session" button can create in. It is the
    /// catalogue's own text, drawn as a text node.
    executor: Option(String),
    /// What the session is to a project (protocol-change/106): the router of one,
    /// the worker of one ticket, or neither. The daemon's own list leaves
    /// project sessions out of every list of conversations, and the home's inbox
    /// reads them through this field, so that a router or a worker that asks or
    /// waits on an approval still reaches the owner as a thread.
    standing: Standing,
  )
}

/// What a session is to a project.
pub type Standing {
  /// The session belongs to no project.
  Ordinary

  /// The session is the router of a project.
  ProjectRouter(
    /// The project's id.
    project: String,
  )

  /// The session is the worker of one ticket of a project.
  ProjectWorker(
    /// The project's id.
    project: String,
    /// The ticket's id.
    ticket: String,
  )

  /// The session runs one code routine of a project.
  ProjectRoutine(
    /// The project's id.
    project: String,
    /// The routine's id.
    routine: String,
  )
}

/// What a member may do in one session. It is the membership's own role, and
/// not the ceiling of the page, which caps every session at once.
pub type Role {
  /// The member may send prompts and answer approvals.
  Operates

  /// The member may only watch.
  Observes
}

/// The word the home's row says for a role.
///
/// ## Examples
///
/// ```gleam
/// assert sessions.role_words(sessions.Observes) == "observer"
/// ```
pub fn role_words(role: Role) -> String {
  case role {
    Operates -> "operator"
    Observes -> "observer"
  }
}

/// What the page calls an entry: its name, or, for a session with no name,
/// "Session " and the first eight characters of its identity. The sidebar and
/// a peer message's "Open" button use the same words, so a session is
/// called one thing on a page.
///
/// ## Examples
///
/// ```gleam
/// assert sessions.label(Entry("0198a2f4-7c3b", "", "/w", 0, Saved, None, None, None, None))
///   == "Session 0198a2f4"
/// ```
pub fn label(entry: Entry) -> String {
  // A name of only whitespace is no name, wherever the label is drawn.
  case string.trim(entry.name) {
    "" -> "Session " <> string.slice(entry.id, 0, 8)
    _ -> entry.name
  }
}

/// What a running session is doing now, as the daemon's activity read
/// (protocol-change/050) says it. The read says more, and only this word
/// reaches the home page; a state the page does not know is no activity, and
/// the row says nothing about it.
pub type Activity {
  /// An escalation is pending: the session waits for its operator to decide.
  NeedsYou

  /// The main strand's last run failed and nothing is running or pending.
  /// Nothing waits on the operator, whose only move is to fix the cause and
  /// send again, so the row says `failed` and not that it needs them.
  Failed

  /// A strand has a current operation.
  Working

  /// Nothing is pending and nothing is running.
  Idle
}

/// One line a strand of a running session wrote about what it is doing, as the
/// daemon's `sessions.activity` row carries it (protocol-change/050): which
/// strand, an optional title the strand chose, and a one-line summary. The
/// harness writes glances for strands it spawns and none for `main` today, so a
/// session with no helper strands has none. All three fields are untrusted model
/// text: a page draws them as text nodes and nowhere else, never as an
/// attribute, a class, a key or a title.
pub type Glance {
  Glance(
    /// The strand the line is about.
    strand: String,
    /// The title the strand gave its work, which may be empty.
    title: String,
    /// What the strand is doing now, on one line.
    summary: String,
  )
}

/// Everything the home page learns about a running session from the daemon's
/// activity read: what it is doing, the last words of its main strand, and what
/// its other strands report.
///
/// `last_message` is the final assistant text of the main strand's last
/// finished run, clipped to 280 bytes by `peer_mail.final_message`. It is what
/// the agent said when it last stopped, not what it is doing now: a session that
/// is `Working` shows the previous run's words until the current one ends, and
/// the page never claims it is a question, only that it is the last thing said.
/// `glances` are the per-strand summaries the harness writes, newest first, at
/// most four. Both are untrusted model text, drawn only as text nodes.
///
/// `last_message_at` and `turn_started_at` are the two times the row carries
/// (protocol-change/050, the addendum on times), in Unix milliseconds. The page
/// formats them; the daemon never does.
pub type Report {
  Report(
    /// What the session is doing, as the sidebar's dots say it.
    activity: Activity,
    /// The last finished run's final text, or nothing before the first run
    /// ended or when the row had to drop it to fit the daemon's bound.
    last_message: Option(String),
    /// What the session's strands say they are doing, which may be empty.
    glances: List(Glance),
    /// When the entry behind `last_message` was written, or nothing when there
    /// is no message or the daemon predates the field. It dates the words, so it
    /// is never present without them.
    last_message_at: Option(Int),
    /// When the turn now running began, from the mint time of its operation, or
    /// nothing while the main strand is idle. It is the start of the current
    /// turn and never the end of the last one.
    turn_started_at: Option(Int),
    /// How many asks the session has open and routed to the owner
    /// (protocol-change/050, the addendum on open asks). A row from a daemon
    /// that predates the field, or whose field is not a whole non-negative
    /// number, says none.
    asks: Int,
    /// What the session's oldest pending approval asks, in one line
    /// (`bash · wants a network grant`), composed by the resident from the
    /// escalation's tool and wanted grants (protocol-change/050, the addendum
    /// on what an approval wants). It is nothing when no approval is pending,
    /// when the daemon predates the member, and when the member is not a
    /// string of at most `wants_bytes` bytes (`wants_of`).
    wants: Option(String),
  )
}

/// Whether a character may stand in a `wants` line: not a control (C0, DEL and
/// C1), not a zero-width character or byte order mark, and not a bidirectional
/// control, which can reorder the words around it and make a tool name read as
/// something else.
fn drawable(point: Int) -> Bool {
  point >= 32
  && { point < 127 || point > 159 }
  && { point < 0x200B || point > 0x200F }
  && { point < 0x202A || point > 0x202E }
  && { point < 0x2066 || point > 0x2069 }
  && point != 0xFEFF
}

/// The place a session is shown under: the repository root the catalogue found
/// for a local session's workspace, and the workspace itself for any other (no
/// repository, or a session on an executor, whose project is not a path on this
/// machine). The session page's crumb and the inbox's eyebrow both name this, so
/// a session in a worktree reads as its repository and not as the directory of
/// its worktree.
///
/// ## Examples
///
/// ```gleam
/// // sessions.place_of(an entry in /src/btcd/.claude/worktrees/x whose project
/// // is /src/btcd) == "/src/btcd"
/// ```
pub fn place_of(entry: Entry) -> String {
  case entry.project, entry.executor {
    option.Some(root), option.None -> root
    option.Some(_), option.Some(_) | option.None, _ -> entry.workspace
  }
}

/// The longest `wants` line, in bytes. The resident cuts to it and the reader
/// refuses a line past it, so neither end trusts the other.
pub const wants_bytes = 120

/// The line a row's `wants` member says, or nothing when the member is empty,
/// longer than `wants_bytes` bytes, or holds a newline or another control
/// character, which a composed line never does.
///
/// ## Examples
///
/// ```gleam
/// assert sessions.wants_of("bash · wants a network grant")
///   == option.Some("bash · wants a network grant")
/// assert sessions.wants_of("") == option.None
/// ```
pub fn wants_of(text: String) -> Option(String) {
  let plain =
    list.all(string.to_utf_codepoints(text), fn(point) {
      drawable(string.utf_codepoint_to_int(point))
    })

  // A line past the bound, an empty one and one with a control are not drawn.
  case text != "" && plain && string.byte_size(text) <= wants_bytes {
    True -> option.Some(text)
    False -> option.None
  }
}

/// What a session page's sidebar learns of another running session from the
/// activity read: what it is doing and how many asks wait on the owner. It is
/// the part of a `Report` a page that draws no model text may be given, so the
/// daemon narrows to it (`server.watches_of`) and the page cannot draw what it
/// was never handed.
pub type Watch {
  Watch(
    /// What the session is doing, as the sidebar's dots say it.
    activity: Activity,
    /// How many open asks the session has routed to the owner.
    asks: Int,
  )
}

/// The activity a state word of the daemon's `sessions.activity` reply names,
/// or nothing for a word this page does not know, including `unknown`.
///
/// ## Examples
///
/// ```gleam
/// assert sessions.activity_of("needs_you") == Ok(sessions.NeedsYou)
/// assert sessions.activity_of("unknown") == Error(Nil)
/// ```
pub fn activity_of(state: String) -> Result(Activity, Nil) {
  case state {
    "needs_you" -> Ok(NeedsYou)
    "working" -> Ok(Working)
    "idle" -> Ok(Idle)
    _ -> Error(Nil)
  }
}

/// The activity a row of the daemon's `sessions.activity` reply names, from its
/// state word and its count of pending approvals. The daemon reports a failed
/// main run with nothing running as `needs_you`, as it does an escalation
/// waiting for a decision (protocol-change/050), and the count tells them
/// apart: no approval is pending, so nothing waits on the operator and the row
/// is `Failed`. A word this page does not know is no activity.
///
/// ## Examples
///
/// ```gleam
/// assert sessions.activity_from("needs_you", 0) == Ok(sessions.Failed)
/// assert sessions.activity_from("needs_you", 2) == Ok(sessions.NeedsYou)
/// ```
pub fn activity_from(state: String, approvals: Int) -> Result(Activity, Nil) {
  case activity_of(state), approvals {
    Ok(NeedsYou), 0 -> Ok(Failed)
    other, _ -> other
  }
}

/// The words a row shows for an activity.
///
/// ## Examples
///
/// ```gleam
/// assert sessions.activity_words(sessions.NeedsYou) == "needs you"
/// ```
pub fn activity_words(activity: Activity) -> String {
  case activity {
    NeedsYou -> "needs you"
    Failed -> "failed"
    Working -> "working"
    Idle -> "idle"
  }
}

/// How long ago `then` was, as `now` sees it, both in Unix milliseconds: "just
/// now" under a minute, then whole minutes, hours and days, and "over a month
/// ago" from thirty days, where the row's `title` has the exact UTC time. A `then` after `now`, as a clock that stepped back gives,
/// is "just now" too. The creation time the catalogue records is the only
/// instant a row has, so this is what "recent" means on the home page.
///
/// ## Examples
///
/// ```gleam
/// assert sessions.ago(7_300_000, 100_000) == "2h ago"
/// ```
pub fn ago(now: Int, then: Int) -> String {
  let seconds = int.max(now - then, 0) / 1000

  // Select coarse human-readable elapsed time label.
  case seconds {
    _ if seconds < 60 -> "just now"
    _ if seconds < 3600 -> int.to_string(seconds / 60) <> "m ago"
    _ if seconds < 86_400 -> int.to_string(seconds / 3600) <> "h ago"
    _ if seconds < 2_592_000 -> int.to_string(seconds / 86_400) <> "d ago"
    _ -> "over a month ago"
  }
}

/// What the daemon answers when a page asks to open another session
/// (protocol-change/051, the addendum on switching sessions), to resume a saved
/// one or to go home (protocol-change/065, the second and third pull
/// requests).
pub type Answer {
  /// The daemon minted a ticket. `path` is the ticket's exchange,
  /// `/ui/sessions/<id>?ticket=<ticket>` or `/ui/home?ticket=<ticket>`, which
  /// the browser navigates to. The ticket is single use and lives 60 seconds.
  Ticketed(path: String)

  /// The daemon minted nothing. Every page shows the fixed words for the
  /// reason (`reason_words`) and never the daemon's own text.
  Declined(reason: Reason)
}

/// Why the daemon declined to mint a ticket.
pub type Reason {
  /// The principal holds no membership in that session, the identity is not a
  /// session's, or the page is an observer's, which may not switch. The
  /// answer is the same for each, so a page learns nothing about sessions it
  /// cannot open.
  NotHeld

  /// The principal holds the session but no process runs it, so a page
  /// opened for it would have nothing to show.
  NotRunning

  /// The daemon could not answer: it was starting, stopping or slow.
  Unavailable

  /// The principal holds the session, but only as an observer, so the daemon
  /// will not run it for them. The control command makes the same refusal
  /// (`OpenSession` needs Operator or Owner on the target), and the page's
  /// words are its, not a claim about the session.
  NotOperator

  /// The daemon tried to open a saved session and it did not become resident
  /// in time, or the registry refused the open (capacity, an archived or
  /// blocked session). The page says one thing for each, and no text from the
  /// open reaches it; the daemon logs the class.
  NotOpened

  /// The daemon could not mint a ticket for the home page: the page's own
  /// standing had ended or its credential no longer authenticates. It is the
  /// one reason a request to go home has, so it has its own words rather than
  /// the switch's, which speak of a session.
  NoHome

  /// The daemon could not mint a ticket for the admin page: the home page's own
  /// standing had ended, its credential no longer authenticates as the owner,
  /// or it was not a home an admin page may be opened from. One reason for all,
  /// so a page learns nothing about which (protocol-change/065, the fifth pull
  /// request).
  NoAdmin
}

/// The words a page shows for a declined switch. They are fixed here, one per
/// reason, so nothing the daemon or a session wrote reaches a browser.
///
/// ## Examples
///
/// ```gleam
/// assert sessions.reason_words(sessions.NotRunning)
///   == "That session is not running. Resume it from a terminal, then open it here."
/// ```
pub fn reason_words(reason: Reason) -> String {
  case reason {
    NotHeld -> "That session is not available to you."
    NotRunning ->
      "That session is not running. Resume it from a terminal, then open it here."
    Unavailable -> "The daemon could not open that session. Try again."
    NotOperator -> "Ask an operator to resume it."
    NotOpened -> "That session did not open. Resume it from a terminal."
    NoHome -> "The daemon could not open the home page. Try again."
    NoAdmin -> "The daemon could not open the admin page. Run loom ui again."
  }
}

/// The sessions of one project, newest first.
pub type Group {
  Group(
    /// The project's key: the repository's root path, or, for a workspace that
    /// belongs to no repository, the workspace itself. Two repositories that
    /// share a base name have different keys, so they never merge.
    project: String,
    /// The workspace a "New session" under this group's heading creates in. It
    /// is the project's own root when one of its sessions runs there, and
    /// otherwise the newest session's workspace, so it is always a workspace
    /// the catalogue lists (`ui_socket.known_workspace` refuses any other).
    workspace: String,
    /// The project's sessions in the order the sidebar draws them.
    entries: List(Entry),
  )
}

/// The key an entry groups under: its project, or its own workspace when it
/// has none. A remote session's key is `executor:name`, as the terminal writes
/// it, because the executor is part of a registered workspace's identity: two
/// executors may each register `app`, and their sessions are not one project.
/// The key is also its heading, since a registered name has no directory name
/// to take.
///
/// ## Examples
///
/// ```gleam
/// let entry = Entry("a", "", "/w/tree", 0, Saved, None, None, Some("/w"), None)
/// assert sessions.project_of(entry) == "/w"
/// let remote = Entry("b", "", "app", 0, Saved, None, None, None, Some("box"))
/// assert sessions.project_of(remote) == "box:app"
/// ```
pub fn project_of(entry: Entry) -> String {
  case entry.executor {
    option.Some(executor) -> executor <> ":" <> entry.workspace
    option.None -> option.unwrap(entry.project, entry.workspace)
  }
}

/// The executor a group's sessions are registered on, or `None` for a group of
/// directories on the daemon's host. Every entry of a group shares a key, and a
/// remote key holds its executor, so the first entry answers for the group.
///
/// ## Examples
///
/// ```gleam
/// assert sessions.executor_of(Group("/w", "/w", [])) == None
/// ```
pub fn executor_of(group: Group) -> Option(String) {
  case group.entries {
    [first, ..] -> first.executor
    [] -> option.None
  }
}

/// The directory name of the worktree an entry runs in, when that differs from
/// its project: the detail a row shows under a project's heading. A session in
/// the project's own checkout, or in no repository, has none.
///
/// ## Examples
///
/// ```gleam
/// let entry = Entry("a", "", "/w/.claude/worktrees/x", 0, Saved, None, None, Some("/w"), None)
/// assert sessions.worktree(entry) == Some("x")
/// ```
pub fn worktree(entry: Entry) -> Option(String) {
  case entry.executor, project_of(entry) == entry.workspace {
    option.Some(_), _ | option.None, True -> option.None
    option.None, False -> option.Some(base_name(entry.workspace))
  }
}

/// The last segment of a path, or the path itself when it has none.
///
/// ## Examples
///
/// ```gleam
/// assert sessions.base_name("/src/loom/") == "loom"
/// ```
pub fn base_name(path: String) -> String {
  string.split(path, "/")
  |> list.filter(fn(segment) { segment != "" })
  |> list.last
  |> result.unwrap(path)
}

/// The heading each group is drawn under, by the group's project key: the
/// project's directory name, which is what a person calls it. Two groups whose
/// names are the same get their parent directory in front ("a/api" and
/// "b/api"), and if that still matches, the whole path, so the headings on a
/// page are always distinct while two repositories never merge.
///
/// ## Examples
///
/// ```gleam
/// let groups = [Group("/a/api", "/a/api", []), Group("/b/api", "/b/api", [])]
/// assert dict.get(sessions.titles(groups), "/a/api") == Ok("a/api")
/// ```
pub fn titles(groups: List(Group)) -> dict.Dict(String, String) {
  let named =
    list.map(groups, fn(group) { #(group.project, base_name(group.project)) })

  // A name that two groups share is qualified by its parent directory.
  let qualified =
    list.map(named, fn(pair) {
      case count(named, pair.1) > 1 {
        True -> #(pair.0, parent_name(pair.0) <> pair.1)
        False -> pair
      }
    })

  // A pair that still collides after that is told apart by the whole path.
  list.map(qualified, fn(pair) {
    case count(qualified, pair.1) > 1 {
      True -> #(pair.0, pair.0)
      False -> pair
    }
  })
  |> dict.from_list
}

// How many headings in a list are this word.
fn count(named: List(#(String, String)), title: String) -> Int {
  list.count(named, fn(pair) { pair.1 == title })
}

/// Extracts the immediate parent directory component of a path, if present.
fn parent_name(path: String) -> String {
  let segments =
    string.split(path, "/")
    |> list.filter(fn(segment) { segment != "" })
    |> list.reverse

  // Match reversed path segments to extract immediate parent folder.
  case segments {
    [_, parent, ..] -> parent <> "/"
    [_] | [] -> ""
  }
}

/// The entries grouped by project and ordered for the sidebar and the home.
///
/// The groups are alphabetical by their project's directory name, ignoring
/// case, and a tie (two projects with one name, or names that differ only in
/// case) is broken by the project path. Nothing about the page's own session
/// enters the order, so selecting another session never moves a group under
/// the reader's cursor. Within a group the sessions run newest first, a tie
/// broken by identity.
///
/// ## Examples
///
/// ```gleam
/// assert sessions.grouped([]) == []
/// ```
pub fn grouped(entries: List(Entry)) -> List(Group) {
  entries
  |> list.group(project_of)
  |> dict_to_groups
  |> list.sort(by_group)
}

/// Converts grouped session dictionary entries into sorted Group structures.
fn dict_to_groups(grouping: dict.Dict(String, List(Entry))) -> List(Group) {
  dict.to_list(grouping)
  |> list.map(fn(pair) {
    let entries = list.sort(pair.1, by_recency)
    Group(project: pair.0, workspace: target(pair.0, entries), entries:)
  })
}

/// Where a new session under the group goes: the project's own root when a
/// session lives there, else the newest session's workspace. Both are
/// workspaces the catalogue lists.
fn target(project: String, entries: List(Entry)) -> String {
  case list.any(entries, fn(entry) { entry.workspace == project }) {
    True -> project
    False ->
      case entries {
        [newest, ..] -> newest.workspace
        [] -> project
      }
  }
}

// Newest first, and by identity when two were created in the same
// millisecond.
fn by_recency(left: Entry, right: Entry) -> order.Order {
  case int.compare(right.created_at, left.created_at) {
    order.Eq -> string.compare(left.id, right.id)
    other -> other
  }
}

/// Orders groups alphabetically by project base directory name, breaking ties by path.
fn by_group(left: Group, right: Group) -> order.Order {
  let name = fn(group: Group) { string.lowercase(base_name(group.project)) }

  // Compare group directory names alphabetically, tie-breaking on full path.
  case string.compare(name(left), name(right)) {
    order.Eq -> string.compare(left.project, right.project)
    other -> other
  }
}
