//// Which open tickets change the same files, and when the host looks.
////
//// Each worker sees its own clone and nothing else, so two of them can rewrite
//// one file without either knowing. The host holds every ticket's latest commit
//// in its own repository, which makes it the one place that can tell. This
//// module decides which commits to compare, when a comparison is owed, and what
//// a finished one says. The host runs Git and draws nothing of its own from it.
////
//// A finding is for the owner to read. Nothing here reaches a worker, a router
//// or the engine: it routes nothing, holds nothing back and is not in the
//// ledger. It can be made again from the tickets' commits, so a restart
//// compares afresh, and an older daemon can still open the project.
////
//// ## What a finding can and cannot say
////
//// A commit is compared only once the host has taken it in, which is when its
//// worker stops. Two workers editing one file at this moment are not seen until
//// both have committed and stopped. A ticket whose files could not be read is
//// counted in `unread`, so that silence about it is not taken for a clean
//// answer.
////
//// ## Flow
////
//// `heads` → `next` → `pairs` → `settled` → `visible`
////
//// 1. `heads` lists the open tickets' commits.
//// 2. `next` says whether to compare them now, and remembers that it did.
//// 3. `pairs` turns the files each commit changed into the pairs that share
////    some, which are the ones worth trying to merge.
//// 4. `settled` files the answer, or the time to try again.
//// 5. `visible` is what the board may still say, since a commit may have moved
////    on while the comparison ran. `path_words` and `merge_word` say it.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set
import gleam/string
import project/model.{type CommitId, type TicketId}
import project/state.{type State, type Ticket}

/// The most tickets compared at once, newest first. Each costs a Git call and
/// the pairs grow with the square of it.
pub const max_heads = 40

/// The most merges the host tries in one comparison. The pairs past it are
/// kept with their merge unknown, so the board's count stays true.
pub const max_merges = 20

/// The most paths kept for a pair. Two tickets may share many thousands, and
/// the board names a few and counts the rest.
pub const max_paths = 3

/// How long the host waits for a comparison before it takes it for lost, in
/// milliseconds. The host gives the task a shorter deadline than this.
pub const lease_ms = 180_000

/// How long after the start of a comparison that failed or left a ticket unread
/// the host tries the same commits again, in milliseconds.
pub const retry_ms = 600_000

/// An open ticket's latest commit.
pub type Head {
  Head(
    /// The ticket.
    ticket: TicketId,
    /// The commit the host took in for it.
    commit: CommitId,
  )
}

/// The files one ticket's commit changed against the project's base.
pub type Changed {
  Changed(
    /// Whose commit it is.
    head: Head,
    /// The paths, as Git names them.
    paths: List(String),
  )
}

/// Whether two commits merge, as Git found by trying.
pub type Merge {
  /// Git merged them with nothing to resolve.
  MergesCleanly

  /// Git left conflicts.
  Conflicts

  /// The merge was not tried or gave no answer.
  MergeUnknown
}

/// Two tickets that change some of the same files.
pub type Overlap {
  Overlap(
    /// The newer ticket's commit.
    left: Head,
    /// The older ticket's commit.
    right: Head,
    /// The first paths both change, in order, at most `max_paths`. Never empty.
    paths: List(String),
    /// How many paths both change.
    path_count: Int,
    /// Whether the two merge.
    merge: Merge,
  )
}

/// What a comparison found.
pub type Findings {
  Findings(
    /// The pairs that share files.
    overlaps: List(Overlap),
    /// The commits whose files could not be read.
    unread: List(Head),
  )
}

/// Where the host's comparing stands. It is memory only.
pub type Watch {
  Watch(
    /// The commits the findings are about, or none before the first answer.
    compared: Option(List(Head)),
    /// The comparison that is out, with when it began.
    going: Option(#(List(Head), Int)),
    /// When the commits already compared are worth trying again, if they are.
    retry_at_ms: Option(Int),
    /// What the last comparison found.
    findings: Findings,
  )
}

/// What the host does next.
pub type Next {
  /// Compare these commits.
  Compare(heads: List(Head))

  /// Nothing is owed.
  Rest
}

/// The findings of a project nothing was compared in.
pub const nothing = Findings(overlaps: [], unread: [])

/// A watch that has compared nothing.
///
/// ## Examples
///
/// ```gleam
/// assert overlap.new().compared == None
/// ```
pub fn new() -> Watch {
  Watch(compared: None, going: None, retry_at_ms: None, findings: nothing)
}

/// The commits of the open tickets, newest ticket first, at most `max_heads`.
///
/// ## Examples
///
/// ```gleam
/// // overlap.heads(engine)
/// ```
pub fn heads(current: State) -> List(Head) {
  open_heads(current) |> list.take(max_heads)
}

/// How many open tickets have a commit that `heads` leaves out for want of
/// room. The board counts them with the unread, since nothing is known of them.
///
/// ## Examples
///
/// ```gleam
/// // overlap.left_out(engine)
/// // -> 0
/// ```
pub fn left_out(current: State) -> Int {
  int.max(0, list.length(open_heads(current)) - max_heads)
}

/// Every open ticket's commit, newest ticket first.
fn open_heads(current: State) -> List(Head) {
  state.tickets_oldest_first(current)
  |> list.reverse
  |> list.filter_map(head_of)
}

/// The commit a ticket is compared by. A ticket that ended, was withdrawn or
/// has no commit has none, and neither has one whose commit the host refused to
/// take in, because the host's repository may not hold it.
fn head_of(ticket: Ticket) -> Result(Head, Nil) {
  case ticket.outcome, ticket.authority, ticket.review, ticket.head {
    None, state.Granted, Some(model.IntakeRefused(_)), Some(_) -> Error(Nil)
    None, state.Granted, _, Some(commit) -> Ok(Head(ticket.id, commit))
    None, state.Granted, _, None -> Error(Nil)
    None, state.Withdrawn(_), _, _ -> Error(Nil)
    Some(_), _, _, _ -> Error(Nil)
  }
}

/// Whether to compare `heads` now, and the watch that remembers the answer.
///
/// One comparison is out at a time. Commits that arrive while it runs are
/// compared when it ends, so a burst of them costs one more and not one each.
///
/// ## Examples
///
/// ```gleam
/// assert overlap.next(overlap.new(), [], 0).1 == overlap.Rest
/// ```
pub fn next(watch: Watch, heads: List(Head), now_ms: Int) -> #(Watch, Next) {
  let watch = without_lost(watch, now_ms)

  // Only a watch with nothing out starts another comparison.
  case watch.going, is_owed(watch, heads, now_ms) {
    None, True -> start(watch, heads, now_ms)
    None, False | Some(_), _ -> #(watch, Rest)
  }
}

/// The watch without a comparison that outlived its lease. Losing one is a
/// failure like any other, so that a repository too slow to compare in time is
/// not compared again without pause.
fn without_lost(watch: Watch, now_ms: Int) -> Watch {
  case watch.going {
    Some(#(heads, began_ms)) if now_ms - began_ms >= lease_ms ->
      failed(watch, heads, began_ms)
    Some(_) | None -> watch
  }
}

/// The watch after a comparison that gave no answer. What the last one found
/// is kept, since `visible` drops whatever no longer holds, and every commit
/// asked about counts as unread until another try.
fn failed(watch: Watch, heads: List(Head), began_ms: Int) -> Watch {
  Watch(
    compared: Some(heads),
    going: None,
    retry_at_ms: Some(began_ms + retry_ms),
    findings: Findings(..watch.findings, unread: heads),
  )
}

/// Whether these commits have no answer yet, or one that is due another try.
fn is_owed(watch: Watch, heads: List(Head), now_ms: Int) -> Bool {
  // A retry is set only by a comparison that left something unanswered.
  let retry = case watch.retry_at_ms {
    Some(at_ms) -> now_ms >= at_ms
    None -> False
  }

  watch.compared != Some(heads) || retry
}

/// Begin comparing. Fewer than two commits have nothing to overlap with, so
/// they are answered here and cost no Git call.
fn start(watch: Watch, heads: List(Head), now_ms: Int) -> #(Watch, Next) {
  case heads {
    [] | [_] -> #(Watch(..new(), compared: Some(heads)), Rest)
    [_, _, ..] -> #(
      Watch(..watch, going: Some(#(heads, now_ms))),
      Compare(heads),
    )
  }
}

/// Files a comparison's answer. An answer to a comparison that is not the one
/// out, because its lease ran out and another began, changes nothing.
///
/// One that failed or left a ticket unread is tried again `retry_ms` after it
/// began. Counting from there means the answer needs no time of its own.
///
/// ## Examples
///
/// ```gleam
/// // overlap.settled(watch, heads, began_ms, Ok(findings))
/// ```
pub fn settled(
  watch: Watch,
  heads: List(Head),
  began_ms: Int,
  answer: Result(Findings, String),
) -> Watch {
  case watch.going == Some(#(heads, began_ms)), answer {
    False, _ -> watch
    True, Ok(findings) ->
      Watch(
        compared: Some(heads),
        going: None,
        retry_at_ms: retry_after(findings, began_ms),
        findings:,
      )
    True, Error(_) -> failed(watch, heads, began_ms)
  }
}

/// When findings are worth asking for again: when a ticket was left unread.
fn retry_after(findings: Findings, began_ms: Int) -> Option(Int) {
  case findings.unread {
    [] -> None
    [_, ..] -> Some(began_ms + retry_ms)
  }
}

/// The findings that still hold: those about commits that are still the open
/// tickets' latest. Conflicts come first, then the pairs in the order found.
///
/// ## Examples
///
/// ```gleam
/// assert overlap.visible(overlap.new(), []) == overlap.nothing
/// ```
pub fn visible(watch: Watch, heads: List(Head)) -> Findings {
  let current = list.contains(heads, _)
  let #(conflicts, others) =
    watch.findings.overlaps
    |> list.filter(fn(each) { current(each.left) && current(each.right) })
    |> list.partition(fn(each) { each.merge == Conflicts })
  Findings(
    overlaps: list.append(conflicts, others),
    unread: list.filter(watch.findings.unread, current),
  )
}

/// The pairs of tickets that change some of the same files, those that share
/// the most first. The merge of each is unknown until the host tries it, which
/// it does for the first `max_merges`.
///
/// A path also meets one beneath it: a ticket that makes `a` a file and one
/// that writes `a/b` can't both land.
///
/// ## Examples
///
/// ```gleam
/// // overlap.pairs([Changed(one, ["a", "b"]), Changed(two, ["b"])])
/// // -> [Overlap(one, two, ["b"], 1, MergeUnknown)]
/// ```
pub fn pairs(changed: List(Changed)) -> List(Overlap) {
  list.combination_pairs(changed)
  |> list.filter_map(fn(pair) {
    case shared(pair.0.paths, pair.1.paths) {
      [] -> Error(Nil)
      paths ->
        Ok(Overlap(
          left: pair.0.head,
          right: pair.1.head,
          paths: list.take(paths, max_paths),
          path_count: list.length(paths),
          merge: MergeUnknown,
        ))
    }
  })
  |> list.sort(fn(a, b) { int.compare(b.path_count, a.path_count) })
}

/// The paths two commits both touch, in order. Where one commit's path is a
/// directory of the other's, the longer path is the one named.
fn shared(left: List(String), right: List(String)) -> List(String) {
  let ours = set.from_list(left)
  let theirs = set.from_list(right)

  // A path counts when the other side has it, or has a directory above it as a
  // file. Both sides are asked, because either may hold the longer path.
  list.append(
    list.filter(left, meets(_, theirs)),
    list.filter(right, meets(_, ours)),
  )
  |> list.unique
  |> list.sort(string.compare)
}

/// Whether a set of paths holds this one or any directory above it.
fn meets(path: String, others: set.Set(String)) -> Bool {
  list.any([path, ..above(path)], set.contains(others, _))
}

/// The directories above a path, the deepest first.
fn above(path: String) -> List(String) {
  let parts = list.reverse(string.split(path, "/"))

  // Each step drops the last component of what is left.
  case parts {
    [] | [_] -> []
    [_, ..rest] -> {
      let parent = string.join(list.reverse(rest), "/")
      [parent, ..above(parent)]
    }
  }
}

/// The word the board uses for a merge.
///
/// ## Examples
///
/// ```gleam
/// assert overlap.merge_word(overlap.Conflicts) == "conflict"
/// ```
pub fn merge_word(merge: Merge) -> String {
  case merge {
    MergesCleanly -> "clean"
    Conflicts -> "conflict"
    MergeUnknown -> "unknown"
  }
}

/// The most characters of a path the board carries.
const path_chars = 80

/// A path as the board carries it: one line, and cut from the front, since the
/// end of a path is what tells two files apart. A worker chooses its file
/// names, so the cut counts code points, which bounds the bytes too.
///
/// ## Examples
///
/// ```gleam
/// assert overlap.path_words("src/a.gleam") == "src/a.gleam"
/// ```
pub fn path_words(path: String) -> String {
  let points =
    string.to_utf_codepoints(path)
    |> list.filter(fn(point) { string.utf_codepoint_to_int(point) >= 32 })
  let extra = list.length(points) - path_chars

  // The mark says that the front is missing.
  case extra > 0 {
    True -> "…" <> string.from_utf_codepoints(list.drop(points, extra + 1))
    False -> string.from_utf_codepoints(points)
  }
}
