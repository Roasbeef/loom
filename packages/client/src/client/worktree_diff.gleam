//// A bounded observation of the attached session's Git working tree.
////
//// The host supplies the workspace and its final sandbox policy once. A
//// request supplies neither paths nor commands: every Git process clears
//// through that session's broker, with filesystem grants demoted to reads.
//// Repository configuration therefore never runs a process in the harness VM.
//// The gateway owns authorization and runs this synchronous body in a bounded
//// worker; the broker monitors that worker and cancels its effects on death.
////
//// Status supplies NUL-delimited identities. Each displayed file is compared
//// separately so a quoted patch header can never select a different filename.
//// Twenty-four files, one execution deadline, and an encoded response ceiling
//// bound the observation. Status and the metadata probes must finish inside
//// the deadline, because they establish the census; per-file patches the
//// deadline does not reach are omitted from it, as the byte ceiling omits
//// files it cannot fit. The captured HEAD is pinned, but status and file reads
//// are not atomic with concurrent edits; this is an observation, not a commit.
////
//// ## Flow
////
//// `capture` → `capture_since` → `capture_status` → `capture_repository` → `capture_files` → `run_git` → `fit_board` → `to_json`
////
//// 1. `capture` supplies an unavailable baseline and calls `capture_since`,
////    which `new_capture` equips with a clock, a deadline and a byte budget.
//// 2. `capture_status` runs `git status` first; a non-repository answers with
////    an empty board, anything else goes on to `capture_repository`.
//// 3. `capture_repository` parses the NUL-delimited identities, adds
////    `capture_untracked`, resolves HEAD with `comparison`, and asks
////    `capture_committed` what changed since the session's baseline.
//// 4. `capture_files` reads at most twenty-four patches one by one through
////    `capture_file`; a spent deadline ends the patch phase early.
//// 5. Every Git call is `run_git`: it checks the deadline and byte budget,
////    clears through the broker, and returns `settled` output.
//// 6. `fit_board` adds files while the encoded board fits the response ceiling,
////    and `to_json` is the form the gateway sends.
//// 7. `starting_revision` is the sibling entry point that records the
////    baseline `capture_since` later compares against.

import broker/broker
import broker/budget
import broker/exec
import broker/policy
import client/bounded_text
import client/clear_call.{type ClearCall}
import client/codemode
import client/daemon/transfer
import core/clock
import core/ids
import core/json
import core/path_segments
import gleam/bit_array
import gleam/bool
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import tools/tool

/// The shared execution deadline, before the broker's cleanup grace.
pub const capture_timeout_ms = 8000

/// Cleanup may outlive execution; an outer worker must allow this grace.
pub const settlement_grace_ms = 5000

/// The maximum number of displayed files and per-file Git calls.
pub const file_limit = 24

/// The most files of one untracked folder that are listed one by one. A folder of
/// more is a single entry, so that it can't fill the board by itself.
const folder_files = 12

/// The complete encoded board fits below the gateway's response ceiling.
pub const board_byte_limit = 40_960

const status_byte_limit = 262_144

const patch_byte_limit = 16_384

const capture_byte_limit = 524_288

/// Session capabilities captured by `serve`, never supplied by a client frame.
pub type Wiring {
  Wiring(
    /// The attached session's absolute workspace, including a repository subtree.
    workspace: String,
    /// Clears one observation process; on a local workspace this is the
    /// session's effect broker, and a placement may supply another.
    clear_call: ClearCall,
    /// The assembled policy, including state masks and linked Git metadata.
    base_policy: policy.SandboxPolicy,
    /// The session's injected wall clock.
    clock: clock.Clock,
    /// Production's required kernel enforcement.
    demand: exec.EnforcementDemand,
    /// The assembled environment; only an allowed PATH is retained.
    env: List(#(String, String)),
    /// A fresh operation seed for each observation.
    entropy: fn() -> Int,
    /// The Git executable every fixed call names, resolved once on the host
    /// by `host_git.program`. On macOS it is never the Xcode shim, whose
    /// `xcrun` cache rewrite would run under the call's file-size limit.
    git: String,
  )
}

/// The durable comparison point captured before this session's runtime starts.
pub type Start {
  /// A validated full object ID, retained across later activations.
  Revision(
    /// The full hexadecimal object identity.
    revision: String,
  )

  /// The repository had no commits before the first turn.
  Empty

  /// No trustworthy starting point was recorded.
  Unavailable(
    /// Why the session cannot establish a historical comparison point.
    reason: String,
  )
}

/// A bounded commit patch stream with an explicit availability description.
pub type Committed {
  Committed(
    /// Scope or the reason that scope could not be established.
    message: String,
    /// Literal commit headers and unified patches.
    patch: String,
    /// Whether bytes were omitted from this stream.
    extent: Extent,
  )
}

/// Whether the repository has a committed comparison base.
pub type Repository {
  /// A pinned HEAD commit supplies the original contents.
  Head

  /// No HEAD exists; present files are additions against an empty original.
  Unborn

  /// Git explicitly reported that this workspace is outside a repository.
  NotRepository
}

/// Whether the displayed data includes everything in the bounded observation.
pub type Extent {
  /// Neither file omission nor a patch excerpt was necessary.
  Complete

  /// A file or the remainder of a patch was omitted by a display bound.
  Limited
}

/// The meaning of a file's patch field.
pub type Content {
  /// A unified text patch, possibly an explicitly marked excerpt.
  Text

  /// Git classified the content as binary; the patch is its summary.
  Binary

  /// Index and worktree changes cancel out relative to the captured HEAD.
  NoNetChange

  /// An untracked directory or nested repository is listed without traversing it.
  MetadataOnly
}

/// One exact workspace-relative identity and the observation made for it.
pub type File {
  File(
    /// The literal UTF-8 pathname, never decoded from a display header.
    path: String,
    /// Git's one-character index status, including a space for unchanged.
    index_status: String,
    /// Git's one-character worktree status, including a space for unchanged.
    worktree_status: String,
    /// The captured unified patch or binary summary.
    patch: String,
    /// How to interpret the patch rather than guessing from empty text.
    kind: Content,
    /// Whether this file's patch was cut at its byte ceiling.
    extent: Extent,
  )
}

/// A transient observation, independent of the conversation's durable sequence.
pub type Board {
  Board(
    /// Unix milliseconds at the start of observation, not a filesystem revision.
    observed_at_ms: Int,
    /// Repository commits after the durable session baseline.
    committed: Committed,
    /// Whether HEAD, an empty original, or no repository was observed.
    repository: Repository,
    /// Files retained within both the count and encoded-byte ceilings.
    entries: List(File),
    /// The count of status entries and untracked records, each untracked
    /// directory counting once. Exact unless `extent` is `Limited` because the
    /// untracked listing was cut, when it is a lower bound.
    total: Int,
    /// Status entries absent from `entries`: beyond the file limit, past the
    /// encoded-byte ceiling, or not reached before the execution deadline.
    omitted: Int,
    /// Whether any file or patch content was omitted.
    extent: Extent,
  )
}

/// Failures never masquerade as a clean repository or an exact file census.
pub type Error {
  /// The one deadline was consumed before another execution could begin,
  /// whether the capture's guard or the broker's budget noticed it first.
  /// Only status and the metadata probes surface it; a patch call that meets
  /// the deadline omits its file instead.
  Deadline

  /// Status or the aggregate process output exceeded its hard bound.
  OutputLimit

  /// Git output was malformed, incomplete, or not representable as UTF-8 paths.
  InvalidOutput

  /// The broker refused clearance without acquiring filesystem authority.
  Refused(reason: String)

  /// The helper failed, timed out, or cancelled the execution.
  ExecutionFailed(reason: String)

  /// No settlement arrived; cancellation was requested before returning.
  NoSettlement

  /// Git returned a real failure, distinct from no-index's differences code.
  GitFailed(code: Int, diagnostic: String)
}

type Capture {
  Capture(
    wiring: Wiring,
    clock: clock.Clock,
    deadline: Int,
    op_id: ids.OpId,
    bytes_left: Int,
  )
}

type Output {
  Output(code: Int, stdout: BitArray, stderr: BitArray, extent: Extent)
}

type Identity {
  Identity(path: String, index_status: String, worktree_status: String)
}

/// Captures the attached workspace under its existing authority.
///
/// Run outside the gateway actor. An execution deadline requests cancellation;
/// the helper's terminal settlement supplies the result. An outer worker's
/// death also cancels through the broker, so timing out does not orphan Git.
///
/// ## Examples
///
/// ```gleam
/// // worktree_diff.capture(session_wiring)
/// ```
pub fn capture(wiring: Wiring) -> Result(Board, Error) {
  capture_since(wiring, Unavailable("Session starting revision unavailable"))
}

/// Captures worktree files and commits from the session's durable baseline.
///
/// ## Examples
///
/// ```gleam
/// // worktree_diff.capture_since(wiring, recorded_start)
/// ```
pub fn capture_since(wiring: Wiring, start: Start) -> Result(Board, Error) {
  let #(observed_at_ms, capture) = new_capture(wiring)
  capture_status(capture, start, observed_at_ms)
}

/// Establishes new capture for the caller, keeping its validation and result policy at this boundary.
fn new_capture(wiring: Wiring) -> #(Int, Capture) {
  let #(observed_at_ms, next_clock) = clock.read(wiring.clock)
  let #(op_id, _) = ids.mint_op(ids.generator(next_clock, wiring.entropy()))
  let capture =
    Capture(
      wiring:,
      clock: next_clock,
      deadline: observed_at_ms + capture_timeout_ms,
      op_id:,
      bytes_left: capture_byte_limit,
    )
  #(observed_at_ms, capture)
}

/// Observes the first-activation revision through the same jailed Git path.
///
/// ## Examples
///
/// ```gleam
/// // worktree_diff.starting_revision(wiring)
/// ```
pub fn starting_revision(wiring: Wiring) -> Start {
  let #(_, capture) = new_capture(wiring)
  let observed = {
    use #(capture, inside) <- result.try(run_git(
      capture,
      ["rev-parse", "--is-inside-work-tree"],
      4096,
    ))
    use Nil <- result.try(successful(inside))
    use #(_, head) <- result.try(run_git(
      capture,
      ["rev-parse", "--verify", "--quiet", "HEAD"],
      4096,
    ))
    use Nil <- result.try(complete(head))
    comparison(head)
  }

  // Decide how to handle observed {.
  case observed {
    Ok(#(Head, revision)) -> Revision(revision)
    Ok(#(Unborn, _)) -> Empty
    Ok(#(NotRepository, _)) ->
      Unavailable("Workspace was not a repository at session start")

    // The reason is stored in `session/git-start`; `error_message` bounds
    // every part of it that the executor chose.
    Error(error) -> Unavailable(error_message(error))
  }
}

/// Establishes capture status for the caller, keeping its validation and result policy at this boundary.
fn capture_status(
  capture: Capture,
  start: Start,
  observed_at_ms: Int,
) -> Result(Board, Error) {
  use #(capture, status) <- result.try(run_git(
    capture,
    [
      "status", "--porcelain=v1", "-z", "--untracked-files=no",
      "--ignore-submodules=dirty", "--", ".",
    ],
    status_byte_limit,
  ))

  // Git's explicit diagnostic distinguishes a non-repository from unreadable
  // metadata. Other failures, including protected metadata, remain failures.
  case status.code, diagnostic(status.stderr) {
    128, "fatal: not a git repository" <> _ ->
      Ok(Board(
        observed_at_ms,
        Committed("Workspace is not a Git repository", "", Complete),
        NotRepository,
        [],
        0,
        0,
        Complete,
      ))
    _, _ -> capture_repository(capture, status, observed_at_ms, start)
  }
}

/// Establishes capture repository for the caller, keeping its validation and result policy at this boundary.
fn capture_repository(
  capture: Capture,
  status: Output,
  observed_at_ms: Int,
  start: Start,
) -> Result(Board, Error) {
  use Nil <- result.try(successful(status))
  use #(capture, prefix) <- result.try(run_git(
    capture,
    ["rev-parse", "--show-prefix"],
    4096,
  ))
  use Nil <- result.try(successful(prefix))
  use Nil <- result.try(complete(prefix))
  use prefix <- result.try(line_value(prefix.stdout))
  use identities <- result.try(parse_status(
    status.stdout,
    status.extent,
    prefix,
  ))
  use #(capture, untracked) <- result.try(capture_untracked(capture, prefix))
  let identities = list.append(identities, untracked)
  use #(capture, head) <- result.try(run_git(
    capture,
    ["rev-parse", "--verify", "--quiet", "HEAD"],
    4096,
  ))
  use Nil <- result.try(complete(head))
  use #(repository, revision) <- result.try(comparison(head))

  let #(capture, committed) =
    capture_committed(capture, start, repository, revision)

  // The count is exact unless a listing was cut at its byte bound, when it is
  // a lower bound (see `whole_records`). Files beyond the displayed prefix are
  // counted, not silently treated as unchanged.
  let total = list.length(identities)
  use files <- result.try(
    capture_files(
      capture,
      list.take(identities, file_limit),
      repository,
      revision,
      [],
    ),
  )
  let board =
    Board(observed_at_ms, committed, repository, [], total, total, Complete)
  Ok(fit_board(board, files))
}

// A failed history read is an explicit unavailable section. The shared deadline
// still prevents subsequent file reads from running beyond the observation.
// On failure, reserve both possible calls' full stdout/stderr allowances because
// an error does not return their partially consumed capture accounting.

/// Establishes capture committed for the caller, keeping its validation and result policy at this boundary.
fn capture_committed(
  capture: Capture,
  start: Start,
  repository: Repository,
  head: String,
) -> #(Capture, Committed) {
  case start, repository {
    Unavailable(reason), _ -> #(
      capture,
      Committed(string.slice(reason, 0, 512), "", Complete),
    )
    _, Unborn -> #(
      capture,
      Committed("No commits since session start", "", Complete),
    )
    _, NotRepository -> #(
      capture,
      Committed("Workspace is not a Git repository", "", Complete),
    )
    _, Head -> {
      case committed_patch(capture, start, head) {
        Ok(value) -> value
        Error(error) -> #(
          Capture(
            ..capture,
            bytes_left: int.max(0, capture.bytes_left - 16_384),
          ),
          Committed(
            "Committed changes unavailable: "
              <> string.slice(error_message(error), 0, 512),
            "",
            Complete,
          ),
        )
      }
    }
  }
}

/// Establishes committed patch for the caller, keeping its validation and result policy at this boundary.
fn committed_patch(
  capture: Capture,
  start: Start,
  head: String,
) -> Result(#(Capture, Committed), Error) {
  use #(capture, range) <- result.try(commit_range(capture, start, head))

  // A merge may add resolution bytes present in neither parent. Compare its
  // first parent explicitly so a clean worktree cannot hide those changes.
  use #(capture, output) <- result.try(run_git(
    capture,
    [
      "log", "--max-count=24", "--format=commit %h%n%s", "-p",
      "--diff-merges=first-parent", "--no-ext-diff", "--no-textconv",
      "--no-color", "--no-renames", "--relative", "--ignore-submodules=dirty",
      "--submodule=short", range, "--", ".",
    ],
    4096,
  ))
  use Nil <- result.try(successful(output))
  use patch <- result.try(patch_text(output.stdout, output.extent))

  // Decide how to handle let message =  patch {.
  let message = case patch {
    "" -> "No commits since session start"
    _ -> "Commits since session start · latest 24 at most"
  }

  Ok(#(capture, Committed(message, patch, output.extent)))
}

/// Establishes commit range for the caller, keeping its validation and result policy at this boundary.
fn commit_range(
  capture: Capture,
  start: Start,
  head: String,
) -> Result(#(Capture, String), Error) {
  // Decide how to handle start {.
  case start {
    Empty -> Ok(#(capture, head))
    Unavailable(reason) -> Error(Refused(reason))
    Revision(base) -> {
      use <- bool.guard(!valid_revision(base), Error(InvalidOutput))
      use #(capture, ancestor) <- result.try(run_git(
        capture,
        ["merge-base", "--is-ancestor", base, head],
        4096,
      ))
      use Nil <- result.try(successful(ancestor))
      Ok(#(capture, base <> ".." <> head))
    }
  }
}

// Tool homes and build caches belong to Loom's generated directories. Exclude
// only their untracked contents before Git enumerates them: filtering a huge
// status afterwards would already have spent the observation's byte budget.
// Tracked files still come from ordinary status, even under these directories.
//
// The blob store no longer lives in the workspace, so nothing writes
// `.blobs/` now. The exclude stays for workspaces an earlier release used,
// whose old store is still on disk and would otherwise list every artifact
// as an untracked file.

/// Lists the untracked entries of the workspace, one per untracked directory.
///
/// `--directory` makes Git stop at the first wholly untracked directory and
/// name it with a trailing slash, and `--no-empty-directory` drops a directory
/// that holds nothing. A tool home with ten thousand files therefore costs one
/// short record, so the listing's size follows the number of directories and
/// loose files rather than the number of files beneath them. That is what keeps
/// the listing under `status_byte_limit` on a workspace with large untracked
/// trees; `capture_file` draws a record ending in a slash as `MetadataOnly`.
///
/// A listing that still exceeds the limit is cut at its last whole record and
/// reported as `Limited`. The tracked changes do not depend on it, so the
/// board degrades to a partial untracked list instead of failing.
fn capture_untracked(
  capture: Capture,
  prefix: String,
) -> Result(#(Capture, List(Identity)), Error) {
  use #(capture, records, _) <- result.try(untracked_records(capture, Collapsed))

  // When the attached directory is itself wholly untracked, Git collapses the
  // listing to that directory's own record, which names no entry inside it.
  // Only then is the flat listing needed; it is bounded like any other, so the
  // worst case is a cut list rather than a failure.
  use #(capture, records) <- result.try(case records == [prefix] {
    True -> {
      use #(capture, records, _) <- result.map(untracked_records(capture, Flat))
      #(capture, records)
    }
    False -> Ok(opened_folders(capture, records))
  })

  use identities <- result.try(
    list.try_map(records, fn(path) { status_identity("?? " <> path, prefix) }),
  )
  Ok(#(capture, identities))
}

/// Replaces each small untracked directory with the files in it.
///
/// A new folder of a few documents is work somebody wants to read, and one record
/// for the folder names none of it. A tool home of thousands is noise and stays
/// one record, which is why Git is asked for the folders first. The files are a
/// second listing, taken only when there is a folder to open. That listing is a
/// help: when it fails or is cut, no count from it can be trusted and every folder
/// stays closed.
fn opened_folders(
  capture: Capture,
  records: List(String),
) -> #(Capture, List(String)) {
  use <- bool.guard(!list.any(records, string.ends_with(_, "/")), #(
    capture,
    records,
  ))

  // A listing that is not whole can't say how many files a folder has.
  case untracked_records(capture, Flat) {
    Error(_) | Ok(#(_, _, Limited)) -> #(capture, records)
    Ok(#(capture, files, Complete)) -> #(
      capture,
      list.flat_map(records, opened(_, files)),
    )
  }
}

/// The files under one record, or the record itself when it is a file, a nested
/// repository, or a folder of more than `folder_files`.
fn opened(record: String, files: List(String)) -> List(String) {
  use <- bool.guard(!string.ends_with(record, "/"), [record])
  let within = list.filter(files, string.starts_with(_, record))

  // A folder with nothing listed under it is a nested repository.
  case within != [] && list.drop(within, folder_files) == [] {
    True -> within
    False -> [record]
  }
}

/// How `untracked_records` asks Git to group untracked files.
type Listing {
  /// One record for each wholly untracked directory.
  Collapsed

  /// One record for each untracked file.
  Flat
}

/// Runs the untracked listing and returns its whole NUL-terminated records, with
/// whether the listing was cut.
fn untracked_records(
  capture: Capture,
  listing: Listing,
) -> Result(#(Capture, List(String), Extent), Error) {
  // The two groupings differ only in whether Git folds an untracked directory
  // into one record.
  let grouping = case listing {
    Collapsed -> ["--directory", "--no-empty-directory"]
    Flat -> []
  }

  use #(capture, output) <- result.try(run_git(
    capture,
    list.flatten([
      ["ls-files", "--others", "--exclude-standard", "--full-name"],
      grouping,
      [
        "-z",
        "--exclude=" <> codemode.work_directory <> "/",
        "--exclude=" <> codemode.legacy_blob_directory <> "/",
        "--",
        ".",
      ],
    ]),
    status_byte_limit,
  ))
  use Nil <- result.try(successful(output))
  use records <- result.try(whole_records(output.stdout, output.extent))
  Ok(#(capture, records, output.extent))
}

/// Splits NUL-framed Git output into its whole records.
///
/// A complete listing must end with the NUL that terminates its last record.
/// A cut listing ends inside a record, or exactly between two; dropping the
/// final piece after splitting on NUL removes the partial record in the first
/// case and an empty string in the second, so a kept record is always whole.
/// A complete listing's final piece is the empty string after its last NUL.
///
/// A cut needs more than `status_byte_limit` (262,144) bytes of records, each
/// at most 4,096 bytes of path plus a short prefix, so at least 63 records
/// existed, more than `file_limit`. The board's `omitted` is then positive and
/// its extent is already `Limited` without a separate flag, and `total` is a
/// lower bound. A change to either constant must re-check that arithmetic.
fn whole_records(
  bytes: BitArray,
  extent: Extent,
) -> Result(List(String), Error) {
  use text <- result.try(patch_text(bytes, extent))
  use <- bool.guard(
    extent == Complete && text != "" && !string.ends_with(text, "\u{0}"),
    Error(InvalidOutput),
  )
  let pieces = string.split(text, "\u{0}")
  Ok(list.take(pieces, list.length(pieces) - 1))
}

/// Establishes comparison for the caller, keeping its validation and result policy at this boundary.
fn comparison(output: Output) -> Result(#(Repository, String), Error) {
  // Decide how to handle output.code {.
  case output.code {
    1 -> Ok(#(Unborn, ""))
    0 -> {
      use revision <- result.try(line_value(output.stdout))

      // Decide how to handle valid_revision(revision) {.
      case valid_revision(revision) {
        True -> Ok(#(Head, revision))
        False -> Error(InvalidOutput)
      }
    }
    code -> Error(GitFailed(code, diagnostic(output.stderr)))
  }
}

fn valid_revision(revision: String) -> Bool {
  { string.byte_size(revision) == 40 || string.byte_size(revision) == 64 }
  && list.all(string.to_graphemes(revision), fn(character) {
    string.contains("0123456789abcdef", character)
  })
}

// Every displayed file costs one jailed Git call, and the jail, not Git, is
// most of that cost: measured on a 32-core Linux host, a call took about a
// tenth of a second idle and three times that beside other jailed work. Two
// dozen patch calls can therefore spend the whole shared deadline by
// themselves. The census is already exact when they start, because status
// fixed `total`, so a patch the deadline did not let finish is an omission
// from that census, counted in `omitted` and marked `Limited` like a
// byte-bound one. Discarding the files already read would turn the large
// workspace this bound exists for into a failed observation.

/// Establishes capture files for the caller, keeping its validation and result policy at this boundary.
fn capture_files(
  capture: Capture,
  identities: List(Identity),
  repository: Repository,
  revision: String,
  reversed: List(File),
) -> Result(List(File), Error) {
  case identities {
    [] -> Ok(list.reverse(reversed))
    [identity, ..rest] ->
      case capture_file(capture, identity, repository, revision) {
        Ok(#(capture, file)) ->
          capture_files(capture, rest, repository, revision, [file, ..reversed])

        // The deadline ends the patch phase for this file and every file
        // after it. Any other failure still fails the observation.
        Error(error) -> {
          use <- bool.guard(!unreached(capture, error), Error(error))
          Ok(list.reverse(reversed))
        }
      }
  }
}

// A call refused at the guard or by the broker's budget never started (see
// `clearance_error`). A call already running when the
// deadline passed is cancelled by the broker's budget and settles as an
// execution failure, often a degraded one because the jail had not finished
// reporting; the clock, not the settlement's wording, attributes it to the
// deadline. An execution failure before the deadline is a real failure.

/// Establishes unreached for the caller, keeping its validation and result policy at this boundary.
fn unreached(capture: Capture, error: Error) -> Bool {
  case error {
    Deadline -> True
    ExecutionFailed(_) -> clock.read(capture.clock).0 >= capture.deadline
    OutputLimit | InvalidOutput | Refused(_) | NoSettlement | GitFailed(_, _) ->
      False
  }
}

/// Establishes capture file for the caller, keeping its validation and result policy at this boundary.
fn capture_file(
  capture: Capture,
  identity: Identity,
  repository: Repository,
  revision: String,
) -> Result(#(Capture, File), Error) {
  let empty =
    File(
      identity.path,
      identity.index_status,
      identity.worktree_status,
      "",
      NoNetChange,
      Complete,
    )

  // An untracked directory, a nested repository included, is one record ending
  // in a slash. It is an identity in this workspace, not permission to
  // recursively diff it.
  use <- bool.guard(
    string.ends_with(identity.path, "/"),
    Ok(#(capture, File(..empty, kind: MetadataOnly))),
  )
  use <- bool.guard(
    repository == Unborn && identity.worktree_status == "D",
    Ok(#(capture, empty)),
  )
  let addition = repository == Unborn || identity.index_status == "?"

  // Decide how to handle let arguments =  addition {.
  let arguments = case addition {
    True ->
      list.append(diff_arguments(), [
        "--no-index", "--", "/dev/null", identity.path,
      ])
    False -> list.append(diff_arguments(), [revision, "--", identity.path])
  }

  use #(capture, output) <- result.try(run_git(
    capture,
    arguments,
    patch_byte_limit,
  ))

  // Decide how to handle use Nil <- result.try( output.code, addition {.
  use Nil <- result.try(case output.code, addition {
    0, _ | 1, True -> Ok(Nil)
    code, _ -> Error(GitFailed(code, diagnostic(output.stderr)))
  })

  use patch <- result.try(patch_text(output.stdout, output.extent))

  // Decide how to handle let kind =  patch {.
  let kind = case patch {
    "" -> NoNetChange
    _ ->
      case string.contains(patch, "\nBinary files ") {
        True -> Binary
        False -> Text
      }
  }

  Ok(#(capture, File(..empty, patch:, kind:, extent: output.extent)))
}

/// Establishes diff arguments for the caller, keeping its validation and result policy at this boundary.
fn diff_arguments() -> List(String) {
  [
    "diff", "--no-ext-diff", "--no-textconv", "--no-color", "--no-renames",
    "--relative", "--ignore-submodules=dirty", "--submodule=short",
    "--src-prefix=a/", "--dst-prefix=b/", "--unified=3",
  ]
}

/// The ceilings of one worktree observation call.
///
/// The `pids` ceiling is a cgroup cap on every task in the jail, threads
/// included, and the jail contains the helper's own restrict-and-exec stage
/// before the observed command starts. That stage is a Go process, and its
/// runtime spawns threads while it installs Landlock. A cap of 8 left it so
/// little room that about one run in ten died with `failed to create new OS
/// thread`, which is exit 2 with no enforcement report. 16 never failed in a
/// measured run but left little margin, and the command may fork helpers of
/// its own. 64 matches the other short jailed tools and still bounds a fork
/// burst, which is all the cap is for.
///
/// ## Examples
///
/// `observation_limits(wall_s: 5, output_bytes: 1024).pids >= 32` holds, so
/// the stage cannot starve itself.
@internal
pub fn observation_limits(
  wall_s wall_s: Int,
  output_bytes output_bytes: Int,
) -> policy.Limits {
  policy.Limits(
    cpu_s: 8,
    wall_s:,
    mem_bytes: 268_435_456,
    pids: 64,
    fsize_bytes: 1_048_576,
    output_bytes:,
  )
}

/// Establishes run git for the caller, keeping its validation and result policy at this boundary.
fn run_git(
  capture: Capture,
  arguments: List(String),
  output_limit: Int,
) -> Result(#(Capture, Output), Error) {
  let #(now, next_clock) = clock.read(capture.clock)
  use <- bool.guard(now >= capture.deadline, Error(Deadline))
  use <- bool.guard(capture.bytes_left <= 1, Error(OutputLimit))
  let remaining = capture.deadline - now
  let wiring = capture.wiring
  let base = read_policy(wiring.base_policy)
  let environment = git_environment(wiring.env, base.env_allow)
  let requirements =
    policy.SandboxPolicy(
      ..base,
      env_allow: list.map(environment, fn(pair) { pair.0 }),
      limits: observation_limits(
        wall_s: { remaining + 999 } / 1000,
        output_bytes: int.min(output_limit, capture.bytes_left / 2),
      ),
    )
  let events = process.new_subject()
  use call <- result.try(
    wiring.clear_call(
      broker.CallSpec(
        op_id: capture.op_id,
        step_id: "worktree-observation",
        base_policy: base,
        requirements:,
        grants: [],
        response: broker.RefuseNarrowed,
        demand: wiring.demand,
        argv: list.append(
          [
            wiring.git, "--no-pager", "--no-optional-locks",
            "--literal-pathspecs", "-c", "core.fsmonitor=false", "-c",
            "status.renames=false", "-c", "core.untrackedCache=false", "-c",
            "submodule.recurse=false",
          ],
          arguments,
        ),
        env: environment,
        cwd: wiring.workspace,
        budget: budget.Budget(1, capture.deadline),
      ),
      events,
      remaining,
    )
    |> result.map_error(clearance_error),
  )

  // No command consumes interactive input. Cancelling on missing settlement
  // requests cleanup; it does not claim that native retirement was observed.
  call.stdin(<<>>, True)
  use collected <- result.try(
    tool.collect_events(events, waiting: remaining + settlement_grace_ms)
    |> result.map_error(fn(_) {
      call.cancel()
      NoSettlement
    }),
  )
  use output <- result.try(settled(collected))
  let used =
    bit_array.byte_size(output.stdout) + bit_array.byte_size(output.stderr)
  Ok(#(
    Capture(..capture, clock: next_clock, bytes_left: capture.bytes_left - used),
    output,
  ))
}

// The guard in `run_git` and the broker's budget read the deadline from
// different clocks, a moment apart. A deadline that passes between the two
// reaches the broker, which refuses the reservation; that refusal is the
// capture's own deadline, not a policy decision, and a patch call meeting
// it must omit its file like one the guard refused.

/// Establishes clearance error for the caller, keeping its validation and result policy at this boundary.
fn clearance_error(refusal: broker.Refusal) -> Error {
  case refusal {
    broker.BudgetRefused(budget.DeadlinePassed(_)) -> Deadline
    broker.BudgetRefused(budget.OutstandingCapReached(_))
    | broker.PolicyRefused(_)
    | broker.InvalidPolicy(_)
    | broker.MintRefused(_)
    | broker.NoHelper(_)
    | broker.OperationAborted
    | broker.BrokerUnavailable -> Refused(string.inspect(refusal))
  }
}

/// Establishes settled for the caller, keeping its validation and result policy at this boundary.
fn settled(collected: tool.Collected) -> Result(Output, Error) {
  // Decide how to handle collected.outcome {.
  case collected.outcome {
    broker.CallFailed(failure) ->
      Error(ExecutionFailed(string.inspect(failure)))
    broker.CallExited(report) -> {
      use <- bool.guard(
        report.cancelled || report.timed_out,
        Error(ExecutionFailed("Git did not complete before cancellation")),
      )

      // Decide how to handle let extent =.
      let extent = case
        collected.stdout_truncated
        || collected.stderr_truncated
        || report.stdout_truncated
        || report.stderr_truncated
      {
        True -> Limited
        False -> Complete
      }

      Ok(Output(report.code, collected.stdout, collected.stderr, extent))
    }
  }
}

/// Restricts the session's existing filesystem view to reads and scratch.
/// Protected paths and required mounts remain intact. Moving writable roots
/// into readable roots preserves their existing read authority without adding
/// a host path; changing only requirements would lose writable-only roots in
/// the policy's separate read and write intersections.
///
/// ## Examples
///
/// ```gleam
/// assert worktree_diff.read_policy(policy.workspace_default("/work"))
///   .writable_roots == []
/// ```
@internal
pub fn read_policy(base: policy.SandboxPolicy) -> policy.SandboxPolicy {
  policy.SandboxPolicy(
    ..base,
    writable_roots: [],
    readable_roots: list.unique(list.append(
      base.readable_roots,
      base.writable_roots,
    )),
    mounts: list.map(base.mounts, fn(mount) {
      policy.Mount(..mount, access: policy.MountReadOnly)
    }),
    network: policy.NetworkOff,
    scratch: policy.ScratchTmpfs,
  )
}

/// Establishes git environment for the caller, keeping its validation and result policy at this boundary.
fn git_environment(
  environment: List(#(String, String)),
  allowed: List(String),
) -> List(#(String, String)) {
  let path =
    list.find(environment, fn(pair) { pair.0 == "PATH" })
    |> result.map(fn(pair) { pair.1 })
    |> result.unwrap("/usr/bin:/bin:/usr/local/bin")

  // No daemon secrets or Git routing variables survive. A nonexistent HOME
  // prevents a tool-owned home from selecting user Git configuration; these
  // constants still require the session's own environment-name permission.
  list.filter(
    [#("PATH", path), #("HOME", "/nonexistent"), #("LANG", "C")],
    fn(pair) { list.contains(allowed, pair.0) },
  )
}

/// Decodes porcelain-v1's NUL framing without interpreting Git's display quoting.
/// Rename detection is disabled at invocation, so each record has one pathname.
/// Non-UTF-8 names refuse the observation rather than changing an identity.
///
/// ## Examples
///
/// ```gleam
/// // worktree_diff.decode_status(<<" M file\u{0}":utf8>>, "")
/// ```
@internal
pub fn decode_status(
  bytes: BitArray,
  prefix: String,
) -> Result(List(File), Error) {
  use identities <- result.map(parse_status(bytes, Complete, prefix))
  list.map(identities, fn(identity) {
    File(
      identity.path,
      identity.index_status,
      identity.worktree_status,
      "",
      NoNetChange,
      Complete,
    )
  })
}

/// Establishes parse status for the caller, keeping its validation and result policy at this boundary.
fn parse_status(
  bytes: BitArray,
  extent: Extent,
  prefix: String,
) -> Result(List(Identity), Error) {
  use records <- result.try(whole_records(bytes, extent))
  list.try_map(records, fn(record) { status_identity(record, prefix) })
}

/// Establishes status identity for the caller, keeping its validation and result policy at this boundary.
fn status_identity(record: String, prefix: String) -> Result(Identity, Error) {
  // Decide how to handle bit_array.from_string(record) {.
  case bit_array.from_string(record) {
    <<index:8, working:8, 32:8, raw_path:bits>> -> {
      use path <- result.try(
        bit_array.to_string(raw_path) |> result.replace_error(InvalidOutput),
      )
      use <- bool.guard(!string.starts_with(path, prefix), Error(InvalidOutput))

      // Path identity is byte-based. A leading combining mark in a filename
      // can join the prefix's final slash into one grapheme, so dropping a
      // grapheme count would silently remove part of the filename.
      use path <- result.try(
        bit_array.slice(
          raw_path,
          string.byte_size(prefix),
          bit_array.byte_size(raw_path) - string.byte_size(prefix),
        )
        |> result.try(bit_array.to_string)
        |> result.replace_error(InvalidOutput),
      )
      use <- bool.guard(!valid_path(path), Error(InvalidOutput))
      use index_status <- result.try(status_character(index))
      use worktree_status <- result.try(status_character(working))
      Ok(Identity(path, index_status, worktree_status))
    }
    _ -> Error(InvalidOutput)
  }
}

/// Establishes status character for the caller, keeping its validation and result policy at this boundary.
fn status_character(byte: Int) -> Result(String, Error) {
  case byte {
    32 -> Ok(" ")
    63 -> Ok("?")
    77 -> Ok("M")
    65 -> Ok("A")
    68 -> Ok("D")
    84 -> Ok("T")
    85 -> Ok("U")
    _ -> Error(InvalidOutput)
  }
}

/// Establishes valid path for the caller, keeping its validation and result policy at this boundary.
fn valid_path(path: String) -> Bool {
  path != ""
  && !string.starts_with(path, "/")
  && list.all(path_segments.split(path), fn(component) {
    component != ".." && component != "."
  })
}

/// Establishes line value for the caller, keeping its validation and result policy at this boundary.
fn line_value(bytes: BitArray) -> Result(String, Error) {
  use text <- result.try(
    bit_array.to_string(bytes) |> result.replace_error(InvalidOutput),
  )

  // Decide how to handle string.ends_with(text, "\n") {.
  case string.ends_with(text, "\n") {
    True -> Ok(string.drop_end(text, 1))
    False -> Error(InvalidOutput)
  }
}

/// Establishes patch text for the caller, keeping its validation and result policy at this boundary.
fn patch_text(bytes: BitArray, extent: Extent) -> Result(String, Error) {
  case extent {
    Complete ->
      bit_array.to_string(bytes) |> result.replace_error(InvalidOutput)
    Limited -> utf8_prefix(bytes, bit_array.byte_size(bytes), 4)
  }
}

/// Establishes utf8 prefix for the caller, keeping its validation and result policy at this boundary.
fn utf8_prefix(
  bytes: BitArray,
  size: Int,
  attempts: Int,
) -> Result(String, Error) {
  case attempts {
    0 -> Error(InvalidOutput)
    _ ->
      case bit_array.slice(bytes, 0, size) |> result.try(bit_array.to_string) {
        Ok(text) -> Ok(text)
        Error(_) -> utf8_prefix(bytes, int.max(0, size - 1), attempts - 1)
      }
  }
}

fn successful(output: Output) -> Result(Nil, Error) {
  case output.code {
    0 -> Ok(Nil)
    code -> Error(GitFailed(code, diagnostic(output.stderr)))
  }
}

fn complete(output: Output) -> Result(Nil, Error) {
  case output.extent {
    Complete -> Ok(Nil)
    Limited -> Error(OutputLimit)
  }
}

fn diagnostic(bytes: BitArray) -> String {
  bytes
  |> bit_array.to_string
  |> result.unwrap("Git returned a non-UTF-8 diagnostic")
  |> bounded_text.clip(512)
}

/// Establishes fit board for the caller, keeping its validation and result policy at this boundary.
fn fit_board(board: Board, files: List(File)) -> Board {
  // Decide how to handle files {.
  case files {
    [] -> board_extent(board)
    [file, ..rest] -> {
      let candidate =
        Board(
          ..board,
          entries: list.append(board.entries, [file]),
          omitted: board.omitted - 1,
        )
        |> board_extent

      // Decide how to handle transfer.encoded_size(to_json(candidate), board_byte_limit) {.
      case transfer.encoded_size(to_json(candidate), board_byte_limit) {
        Ok(_) -> fit_board(candidate, rest)
        Error(_) -> Board(..board, extent: Limited)
      }
    }
  }
}

/// Establishes board extent for the caller, keeping its validation and result policy at this boundary.
fn board_extent(board: Board) -> Board {
  let limited =
    board.omitted > 0
    || list.any(board.entries, fn(file) { file.extent == Limited })
  Board(..board, extent: case limited {
    True -> Limited
    False -> Complete
  })
}

/// Encodes the optional `worktree_diff` snapshot field from one observation.
/// Exact paths remain JSON strings; terminal escaping belongs to the renderer.
///
/// ## Examples
///
/// ```gleam
/// // worktree_diff.to_json(board)
/// ```
pub fn to_json(board: Board) -> json.JsonValue {
  json.Object([
    #("source", json.String("git")),
    #(
      "committed",
      json.Object([
        #("message", json.String(board.committed.message)),
        #("patch", json.String(board.committed.patch)),
        #("extent", json.String(extent_text(board.committed.extent))),
      ]),
    ),
    #("observed_at_ms", json.Int(board.observed_at_ms)),
    #(
      "repository",
      json.String(case board.repository {
        Head -> "head"
        Unborn -> "unborn"
        NotRepository -> "not_repository"
      }),
    ),
    #("entries", json.Array(list.map(board.entries, file_json))),
    #("total", json.Int(board.total)),
    #("omitted", json.Int(board.omitted)),
    #("extent", json.String(extent_text(board.extent))),
  ])
}

/// Establishes file json for the caller, keeping its validation and result policy at this boundary.
fn file_json(file: File) -> json.JsonValue {
  json.Object([
    #("path", json.String(file.path)),
    #("index_status", json.String(file.index_status)),
    #("worktree_status", json.String(file.worktree_status)),
    #("patch", json.String(file.patch)),
    #(
      "kind",
      json.String(case file.kind {
        Text -> "text"
        Binary -> "binary"
        NoNetChange -> "no_net_change"
        MetadataOnly -> "metadata_only"
      }),
    ),
    #("extent", json.String(extent_text(file.extent))),
  ])
}

fn extent_text(extent: Extent) -> String {
  case extent {
    Complete -> "complete"
    Limited -> "limited"
  }
}

/// Describes a classified failure without presenting it as empty changes.
///
/// ## Examples
///
/// ```gleam
/// assert worktree_diff.error_message(worktree_diff.Deadline)
///   == "worktree observation exceeded its shared deadline"
/// ```
pub fn error_message(error: Error) -> String {
  case error {
    Deadline -> "worktree observation exceeded its shared deadline"
    OutputLimit -> "worktree observation exceeded its output budget"
    InvalidOutput ->
      "Git output could not be decoded without changing file identity"

    // Over the tunnel these reasons are the executor's text, which lands in
    // the stored baseline, the peer observation's fact and the board, so
    // each is clipped here, by bytes (`bounded_text`), to 512.
    Refused(reason) ->
      "worktree observation was refused: " <> bounded_text.clip(reason, 512)
    ExecutionFailed(reason) ->
      "worktree observation failed: " <> bounded_text.clip(reason, 512)
    NoSettlement ->
      "worktree observation did not settle; cancellation was requested"
    GitFailed(code, diagnostic) ->
      "Git exited " <> int.to_string(code) <> ": " <> diagnostic
  }
}

/// Captures bounded repository identity for peer discovery at activation.
/// The timestamp makes this an observation, never an authority decision or a
/// promise that the branch cannot change after the session starts.
///
/// ## Examples
///
/// ```gleam
/// // worktree_diff.peer_observation(wiring)
/// ```
pub fn peer_observation(wiring: Wiring) -> json.JsonValue {
  let #(now, capture) = new_capture(wiring)
  let observed = {
    use #(capture, root) <- result.try(run_git(
      capture,
      ["rev-parse", "--show-toplevel"],
      4096,
    ))
    use Nil <- result.try(successful(root))
    use root <- result.try(line_value(root.stdout))
    use #(capture, common) <- result.try(run_git(
      capture,
      ["rev-parse", "--path-format=absolute", "--git-common-dir"],
      4096,
    ))
    use Nil <- result.try(successful(common))
    use common <- result.try(line_value(common.stdout))
    use #(_, branch) <- result.try(run_git(
      capture,
      ["symbolic-ref", "--quiet", "--short", "HEAD"],
      4096,
    ))
    use Nil <- result.try(complete(branch))

    // Decide how to handle use branch <- result.try( branch.code, branch.stdout, branch.stderr {.
    use branch <- result.try(case branch.code, branch.stdout, branch.stderr {
      0, stdout, _ -> line_value(stdout)
      1, <<>>, <<>> -> Ok("")
      code, _, stderr -> Error(GitFailed(code, diagnostic(stderr)))
    })

    Ok(
      json.Object([
        #("repository_root", json.String(root)),
        #("common_directory", json.String(common)),
        #("branch", case branch {
          "" -> json.Null
          other -> json.String(other)
        }),
      ]),
    )
  }
  json.Object([
    #("observed_at_ms", json.Int(now)),
    #("observed_on", json.String("session_activation")),
    #("repository", case observed {
      Ok(value) -> value
      Error(error) ->
        json.Object([#("unavailable", json.String(error_message(error)))])
    }),
  ])
}
