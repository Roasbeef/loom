//// The rule that sorts the home page's running sessions into the attention
//// inbox: which group a session belongs to, what kind of thread it is, the
//// words of its one-line head, and whether the page lands on the inbox or on
//// the new-session form.
////
//// The module is pure. It imports no Lustre and reads no clock, so every
//// decision the inbox makes is a function of the activity reports the daemon
//// handed the page (`web_view/sessions.Report`), and a test can state the rule
//// without drawing a page. `web_view/view/inbox` draws what this module
//// decides and decides nothing itself.
////
//// Phase 0 knows only what a report says: an activity, the main strand's last
//// finished message and the strands' glances. It has no times, so no group is
//// ranked by age and no row prints one, and it has no asks, so a session whose
//// last words may be a question is not claimed to hold one. The `Waiting` group
//// is that stand-in: an idle session that said something when it stopped. The
//// page words it as the last thing said and never as a question.
////
//// Everything a report holds is untrusted model text except the activity,
//// which the daemon derives from the session's state. The rule only measures
//// and cuts that text, and the view draws it as text nodes.
////
//// ## Flow
////
//// `kind` → `group` → `grouped` / `grouped_with` → `selection` → `head`
////
//// 1. `kind` reads one report's activity and last message, and `words` says it.
//// 2. `group` places a kind in one of four groups, and `grouped` collects
////    threads into the groups, each ordered by session name.
////    `grouped_with` also moves the idle sessions whose worktree holds changes
////    into "To review", and keeps a quiet session that has a row in the
////    attention feed out of "Quiet", where it would be drawn a second time.
//// 3. `selection` names the thread the reading pane shows, and `head` words a
////    thread's one line.
//// 4. `landing` and `headline` summarise every report the page holds.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import session_view/markdown
import web_view/sessions.{type Report}

/// The longest head, in graphemes, including the ellipsis a cut head ends in.
pub const head_graphemes = 120

/// The five groups the inbox lists, in the order it draws them.
pub type Group {
  /// A session that is blocked on the owner: an approval is pending, or its
  /// last run failed and only the owner can fix the cause.
  NeedsYou

  /// A finished session whose worktree is not known to be clean: it is idle, it
  /// said something when it stopped, and the page's read of its tree found
  /// files or has not been made yet (`web_view/review_scan_rule`). A session
  /// leaves it for "Waiting" only when a successful read says its tree is
  /// clean, so the list does not reshuffle as the scan works. Only a page that
  /// may read a worktree has this group.
  ToReview

  /// An idle session that said something when it stopped. Phase 0 cannot tell
  /// a question from a report, so the group is worded as "waiting" and the
  /// message as the last thing said.
  Waiting

  /// A session that is working now.
  Updates

  /// An idle session that has said nothing: nothing to read, nothing to do.
  Quiet
}

/// What a session's thread is about, derived from its report. The words are
/// what the row's eyebrow and the reading pane's eyebrow say.
pub type Kind {
  /// An approval is pending. The page says so and sends the owner to the
  /// session's own page, where the decision is made.
  ApprovalPending

  /// The main strand's last run failed and nothing is running or pending.
  Failed

  /// Idle with a last message.
  Idle

  /// Working now.
  Working

  /// Idle with nothing said.
  Settled
}

/// Where the page lands: the inbox when something waits or runs, and the
/// new-session form otherwise.
pub type Landing {
  /// Something needs the owner, waits on the owner's reading, or runs.
  Inbox

  /// Every running session is quiet, or none runs: the owner came to start one.
  Form
}

/// One session as the inbox draws it: the catalogue's identity and display
/// name beside the daemon's report. The name is the catalogue's, written by
/// the owner, and orders the thread within its group.
pub type Thread {
  Thread(
    /// The session's identity, which the row's press opens.
    id: String,
    /// The display name the page shows, as `sessions.label` words it.
    name: String,
    /// The place the session is shown under (`sessions.place_of`): the
    /// repository root of a local session the catalogue placed in one, else its
    /// workspace, or empty when it has none: the host's own text, a path or an
    /// executor's registered name.
    workspace: String,
    /// What the daemon's activity read said of the session.
    report: Report,
  )
}

/// The kind of thread a report makes. `NeedsYou` means an approval is pending
/// (`sessions.activity_from` turns a failed run into `Failed`), and a message
/// that is only whitespace is no message.
///
/// ## Examples
///
/// ```gleam
/// let report = sessions.Report(sessions.Idle, option.Some("Done."), [], None, None, 0, None)
/// assert inbox_rule.kind(report) == inbox_rule.Idle
/// ```
pub fn kind(report: Report) -> Kind {
  case report.activity {
    sessions.NeedsYou -> ApprovalPending
    sessions.Failed -> Failed
    sessions.Working -> Working
    sessions.Idle ->
      case said(report) {
        Some(_) -> Idle
        None -> Settled
      }
  }
}

/// The words of a kind: `Approval`, `Failed`, `Waiting`, `Update` or `Quiet`.
///
/// ## Examples
///
/// ```gleam
/// assert inbox_rule.words(inbox_rule.ApprovalPending) == "Approval"
/// ```
pub fn words(kind: Kind) -> String {
  case kind {
    ApprovalPending -> "Approval"
    Failed -> "Failed"
    Idle -> "Waiting"
    Working -> "Update"
    Settled -> "Quiet"
  }
}

/// The group a report belongs to.
///
/// ## Examples
///
/// ```gleam
/// let report = sessions.Report(sessions.Working, option.None, [], None, None, 0, None)
/// assert inbox_rule.group(report) == inbox_rule.Updates
/// ```
pub fn group(report: Report) -> Group {
  case kind(report) {
    ApprovalPending | Failed -> NeedsYou
    Idle -> Waiting
    Working -> Updates
    Settled -> Quiet
  }
}

/// The heading a group is drawn under.
///
/// ## Examples
///
/// ```gleam
/// assert inbox_rule.group_words(inbox_rule.NeedsYou) == "Needs you"
/// ```
pub fn group_words(group: Group) -> String {
  case group {
    NeedsYou -> "Needs you"
    ToReview -> "To review"
    Waiting -> "Waiting"
    Updates -> "Updates"
    Quiet -> "Quiet"
  }
}

/// Where the page lands for these reports: the inbox when any session needs the
/// owner, failed, works, or is idle with something said, and the form when
/// every report is quiet or there are none.
///
/// ## Examples
///
/// ```gleam
/// assert inbox_rule.landing([]) == inbox_rule.Form
/// ```
pub fn landing(reports: List(Report)) -> Landing {
  case list.any(reports, fn(report) { group(report) != Quiet }) {
    True -> Inbox
    False -> Form
  }
}

/// The threads collected into the groups that hold any, in the order the inbox
/// draws them. A thread is placed by its report, and the threads of a group are
/// ordered by session name and then by identity, because phase 0 has no times
/// to rank by and the order must not move between two reads of the same
/// reports.
///
/// ## Examples
///
/// ```gleam
/// assert inbox_rule.grouped([]) == []
/// ```
pub fn grouped(threads: List(Thread)) -> List(#(Group, List(Thread))) {
  grouped_with(threads, [], [])
}

/// The threads collected as `grouped` does, with the idle threads named in
/// `reviewing` moved from "Waiting" to "To review", and the threads named in
/// `attending` left out of "Quiet". Only an idle thread moves: a session that is
/// working, failed or waiting on an approval is where its report puts it
/// whatever its tree holds.
///
/// `attending` is the sessions that have a row in the attention feed: an open
/// ask, a stuck strand or a find. Such a session may say nothing and be idle,
/// which its report files as quiet, yet the feed draws its row under "Needs you"
/// or "Finds". The quiet line's gloss says no one is waiting on the owner, so
/// the session is not on that line as well; the feed's row is where it appears.
///
/// ## Examples
///
/// ```gleam
/// assert inbox_rule.grouped_with([], ["a"], ["b"]) == []
/// ```
pub fn grouped_with(
  threads: List(Thread),
  reviewing: List(String),
  attending: List(String),
) -> List(#(Group, List(Thread))) {
  [NeedsYou, ToReview, Waiting, Updates, Quiet]
  |> list.filter_map(fn(wanted) {
    let members =
      threads
      |> list.filter(fn(thread) {
        placed(thread, reviewing, attending) == Ok(wanted)
      })
      |> list.sort(by_name)

    // A group with no thread is not listed, so the page draws no empty header.
    case members {
      [] -> Error(Nil)
      [_, ..] -> Ok(#(wanted, members))
    }
  })
}

/// The group a thread is drawn in once the sessions to review and the sessions
/// with a feed row are known, or nothing when the feed's row is its only place.
fn placed(
  thread: Thread,
  reviewing: List(String),
  attending: List(String),
) -> Result(Group, Nil) {
  case group(thread.report), list.contains(reviewing, thread.id) {
    Waiting, True -> Ok(ToReview)
    Quiet, _ ->
      case list.contains(attending, thread.id) {
        True -> Error(Nil)
        False -> Ok(Quiet)
      }
    other, _ -> Ok(other)
  }
}

/// The identity of the thread the reading pane shows: the chosen one when the
/// groups hold it, and otherwise the first thread of the first group. A choice
/// of a session that is no longer listed falls back to the first thread, so a
/// stale selection never leaves the pane empty while threads exist.
///
/// ## Examples
///
/// ```gleam
/// assert inbox_rule.selection([], None) == None
/// ```
pub fn selection(
  groups: List(#(Group, List(Thread))),
  chosen: Option(String),
) -> Option(String) {
  let threads = list.flat_map(groups, fn(entry) { entry.1 })

  let listed =
    option.map(chosen, fn(id) {
      list.any(threads, fn(thread) { thread.id == id })
    })

  // A choice the groups still hold stands, and any other falls back to the
  // first thread, so a stale choice never leaves the pane empty.
  case listed {
    Some(True) -> chosen
    Some(False) | None -> first_of(threads)
  }
}

/// A thread's one-line head: the first line of the last message with any
/// words, else the newest glance's summary, else the words of its kind. The
/// line is cut to `head_graphemes` graphemes on a grapheme boundary, and a cut
/// line ends in an ellipsis within that count, so a combined character is
/// never split.
///
/// ## Examples
///
/// ```gleam
/// let report = sessions.Report(sessions.Idle, option.Some("Done.\nMore."), [], None, None, 0, None)
/// assert inbox_rule.head(report) == "Done."
/// ```
pub fn head(report: Report) -> String {
  // An approval's subject is what it asks, when the daemon said, and the kind's
  // word otherwise. Its last message is never the subject: it is what the agent
  // said before it stopped, not what it asks.
  case kind(report), report.wants {
    ApprovalPending, Some(wants) -> cut(wants)
    ApprovalPending, None -> words(ApprovalPending)
    Idle, _ | Failed, _ | Working, _ | Settled, _ ->
      cut(line_of(first_line(report), report))
  }
}

/// The line a head is cut from: the message's first line when there is one,
/// then what a strand says it is doing, and the kind's own words when neither
/// says anything.
fn line_of(first: Option(String), report: Report) -> String {
  // The message's words come first.
  case first {
    Some(line) -> line
    None ->
      case newest_summary(report) {
        Some(summary) -> summary
        None -> words(kind(report))
      }
  }
}

/// The name a thread is drawn under: its own, or "Session " and the first eight
/// characters of its identity when it has none, the words `sessions.label`
/// gives an unnamed session.
///
/// ## Examples
///
/// ```gleam
/// let report = sessions.Report(sessions.Idle, option.None, [], None, None, 0, None)
/// let thread = inbox_rule.Thread("abcdef012345", " ", "", report)
/// assert inbox_rule.shown_name(thread) == "Session abcdef01"
/// ```
pub fn shown_name(thread: Thread) -> String {
  case string.trim(thread.name) {
    "" -> "Session " <> string.slice(thread.id, 0, 8)
    named -> named
  }
}

/// A thread's one-line head: `head` when the report says anything, and
/// otherwise the session's name, so a row never reads as a bare kind word such
/// as "Update" that names no session.
///
/// ## Examples
///
/// ```gleam
/// let report = sessions.Report(sessions.Working, option.None, [], None, None, 0, None)
/// let thread = inbox_rule.Thread("abcdef012345", "build", "", report)
/// assert inbox_rule.thread_head(thread) == "build"
/// ```
pub fn thread_head(thread: Thread) -> String {
  let report = thread.report
  let first = first_line(report)

  // An approval is titled by what it asks, and by the session's name when the
  // daemon did not say. Its last message and glances are never its subject.
  // Any other thread's own words win, and the name stands in only when it has
  // none.
  case kind(report), report.wants {
    ApprovalPending, Some(wants) -> cut(wants)
    ApprovalPending, None -> cut(shown_name(thread))
    Idle, _ | Failed, _ | Working, _ | Settled, _ ->
      case first, newest_summary(report) {
        None, None -> cut(shown_name(thread))
        Some(_), _ | None, Some(_) -> cut(line_of(first, report))
      }
  }
}

/// Whether a message is a single line whose words are exactly a head, so the
/// head already says all of it. A message of several lines or blocks is not
/// held whole by its first line, and a head that was cut is not equal to it.
///
/// ## Examples
///
/// ```gleam
/// assert inbox_rule.head_holds("**Done.**\n", "Done.")
/// assert !inbox_rule.head_holds("Done.\n\nMore.", "Done.")
/// ```
pub fn head_holds(text: String, head: String) -> Bool {
  let trimmed = string.trim(text)

  !string.contains(trimmed, "\n") && plain_words(trimmed) == head
}

/// The headline over the list: how many sessions need the owner, and what the
/// count read. `running` is how many running sessions the page lists and
/// `reports` is what the daemon answered for, which may be fewer, since the read
/// has a deadline and a bound. Saved sessions are never read, and the line says
/// so, so no count claims more than it looked at.
///
/// ## Examples
///
/// ```gleam
/// assert inbox_rule.headline([], 0)
///   == "Nothing needs you · in 0 running sessions; saved sessions not checked"
/// ```
pub fn headline(reports: List(Report), running: Int) -> String {
  let needing = list.count(reports, fn(report) { group(report) == NeedsYou })
  let answered = list.length(reports)

  // The count is worded for one and for many, and for none.
  let first = case needing {
    0 -> "Nothing needs you"
    1 -> "1 needs you"
    many -> int.to_string(many) <> " need you"
  }

  // The line says how many sessions answered only when some did not, so a
  // count never claims more than the daemon read.
  let read = case answered < running {
    True -> ", " <> int.to_string(answered) <> " answered"
    False -> ""
  }

  first
  <> " · in "
  <> int.to_string(running)
  <> case running {
    1 -> " running session"
    _ -> " running sessions"
  }
  <> read
  <> "; saved sessions not checked"
}

/// The last message when it has any words in it, so a message of whitespace is
/// no message and the session is not offered as having said something.
fn said(report: Report) -> Option(String) {
  case report.last_message {
    Some(text) ->
      case string.trim(text) {
        "" -> None
        _ -> Some(text)
      }
    None -> None
  }
}

/// The first line of the message that has words in it, trimmed, with its
/// Markdown markers removed, so a title reads `Done.` and not `**Done.**`.
fn first_line(report: Report) -> Option(String) {
  case said(report) {
    Some(text) ->
      string.split(text, "\n")
      |> list.map(string.trim)
      |> list.find(fn(line) { line != "" })
      |> result.map(plain_words)
      |> option.from_result
    None -> None
  }
}

/// A line's words without Markdown markers: the text of its paragraph or
/// heading. A line that opens another construct, such as a list item or a code
/// fence, is kept as written.
fn plain_words(line: String) -> String {
  markdown.parse(line)
  |> list.find_map(fn(block) {
    case block {
      markdown.Paragraph(inlines:) | markdown.Heading(inlines:, ..) ->
        Ok(markdown.plain(inlines))
      markdown.CodeBlock(..)
      | markdown.Quote(..)
      | markdown.Alert(..)
      | markdown.BulletList(..)
      | markdown.OrderedList(..)
      | markdown.Table(..)
      | markdown.Footnote(..)
      | markdown.Rule -> Error(Nil)
    }
  })
  |> result.unwrap(line)
  |> keep_when_empty(line)
}

/// The words, or the line as written when stripping the markers left nothing.
fn keep_when_empty(words: String, line: String) -> String {
  case string.trim(words) {
    "" -> line
    _ -> words
  }
}

/// The newest glance's summary, when the glances are newest first (as the daemon
/// writes them) and that one says something.
fn newest_summary(report: Report) -> Option(String) {
  case report.glances {
    [newest, ..] ->
      case string.trim(newest.summary) {
        "" -> None
        summary -> Some(summary)
      }
    [] -> None
  }
}

/// Cuts a line to `head_graphemes`, ending in an ellipsis inside the count.
fn cut(line: String) -> String {
  let graphemes = string.to_graphemes(line)

  // A line within the cap is untouched, and a longer one loses its tail.
  case list.drop(graphemes, head_graphemes) {
    [_, ..] ->
      graphemes
      |> list.take(head_graphemes - 1)
      |> string.concat
      |> string.append("…")
    [] -> line
  }
}

/// Orders threads by name, and a tie by identity, so two reads of the same
/// reports list the same order.
fn by_name(left: Thread, right: Thread) -> order.Order {
  case string.compare(left.name, right.name) {
    order.Eq -> string.compare(left.id, right.id)
    order.Lt -> order.Lt
    order.Gt -> order.Gt
  }
}

/// The identity of the first thread, or nothing when there is none.
fn first_of(threads: List(Thread)) -> Option(String) {
  case threads {
    [thread, ..] -> Some(thread.id)
    [] -> None
  }
}

/// The group a rail folder shows, as the left column of Home lists them under
/// "Everything, by need". A folder is a filter on the inbox's list and nothing
/// the daemon is told: the page keeps the chosen one in its model for as long as
/// the page lives.
pub type Folder {
  /// Every group, in the order the inbox draws them.
  Everything

  /// Approvals, asks and stuck strands, which wait on the owner.
  Needing

  /// Finished sessions and their trees, waiting on a read.
  Reviewing

  /// The finds the sessions noticed outside their tasks.
  Finding

  /// Sessions that are working with nothing asked.
  Updating

  /// Project tickets that wait on a person.
  Projecting
}

/// The words of a folder in the rail: "Everything, by need" for the one that
/// shows every group, and the group's own name for the others.
///
/// ## Examples
///
/// ```gleam
/// assert inbox_rule.folder_words(inbox_rule.Everything) == "Everything, by need"
/// ```
pub fn folder_words(folder: Folder) -> String {
  case folder {
    Everything -> "Everything, by need"
    Needing -> "Needs you"
    Reviewing -> "To review"
    Finding -> "Finds"
    Updating -> "Updates"
    Projecting -> "Projects"
  }
}

/// The plain-case gloss that sits at the right of a group's band, saying in a
/// few words what the group holds. The words are the final design's
/// (`docs/design-notes/attention-inbox/final/mockup.html`) for the groups it
/// draws. "Waiting" is the same kind of thing as "To review" for a page that
/// cannot read a tree, so it says the same.
///
/// ## Examples
///
/// ```gleam
/// assert inbox_rule.gloss(inbox_rule.Updates)
///   == "working, nothing asked; message them here"
/// ```
pub fn gloss(group: Group) -> String {
  case group {
    NeedsYou -> "agents stopped for you"
    ToReview | Waiting -> "finished, waiting on your read"
    Updates -> "working, nothing asked; message them here"
    Quiet -> "no one is waiting on you"
  }
}

/// Whether the counts in the rail looked at the saved sessions.
pub type Saved {
  /// The page reads no catalogue summary, so saved sessions are not counted.
  SavedUnchecked

  /// The page counts each saved session from the catalogue's summary.
  SavedFromCatalogue
}

/// The note under the rail's folders: how many running sessions the counts read,
/// out of how many the page lists, and whether the saved ones were read too.
/// `read` is the number the daemon's activity read answered for and `listed` is
/// every running session the page lists, which the rail's top line also says, so
/// the two statements agree. A read that has not reached every session says so,
/// since a count must not claim more than it looked at.
///
/// ## Examples
///
/// ```gleam
/// assert inbox_rule.count_note(6, 6, inbox_rule.SavedUnchecked)
///   == "Counts read 6 running sessions. Saved sessions are not checked."
/// assert inbox_rule.count_note(2, 4, inbox_rule.SavedUnchecked)
///   == "Counts read 2 of 4 running sessions. Saved sessions are not checked."
/// ```
pub fn count_note(read: Int, listed: Int, saved: Saved) -> String {
  // A read that covered every listed session names one number, and a partial
  // one names both. One session is worded in the singular.
  let sessions = case read == listed, listed {
    True, 1 -> "1 running session"
    True, _ -> int.to_string(listed) <> " running sessions"
    False, _ ->
      int.to_string(read)
      <> " of "
      <> int.to_string(listed)
      <> case listed {
        1 -> " running session"
        _ -> " running sessions"
      }
  }

  // Whether the saved sessions were read decides the note's second sentence.
  case saved {
    SavedUnchecked ->
      "Counts read " <> sessions <> ". Saved sessions are not checked."
    SavedFromCatalogue ->
      "Counts read "
      <> sessions
      <> " live and each saved session from the catalogue's summary."
  }
}
