//// Worktree observations through the real session broker and jailed Git.
////
//// The fixtures own their repositories outside the source checkout. Git setup
//// uses the same broker as capture, under the writable fixture policy; capture
//// must demote that policy before invoking Git. Exact pathname and net-change
//// assertions distinguish filesystem observations from captured tool history.

import broker/broker
import broker/budget
import broker/exec
import broker/framing
import broker/policy
import client/clear_call
import client/daemon/transfer
import client/session_git
import client/worktree_diff
import core/clock
import core/ids
import core/json
import core/register
import core/tx
import gleam/bit_array
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/string
import host/bootstrap
import session/session
import simplifile
import storage/storage
import support/fake_clear_call
import support/worktree_wiring
import tools/tool

pub fn porcelain_keeps_whitespace_and_newline_identity_test() {
  let assert Ok(files) =
    worktree_diff.decode_status(
      bit_array.from_string(" M sub/a b\u{0}?? sub/-line\nname\u{0}"),
      "sub/",
    )
    as "NUL records retain exact paths"
  let assert [first, second] = files as "there are two identities"
  assert first.path == "a b"
  assert first.index_status == " "
  assert first.worktree_status == "M"
  assert second.path == "-line\nname"
  assert second.index_status == "?"
  let assert Ok([combining]) =
    worktree_diff.decode_status(
      bit_array.from_string("?? sub/\u{0301}name\u{0}"),
      "sub/",
    )
    as "prefix removal cannot consume a leading combining code point"
  assert combining.path == "\u{0301}name"
}

pub fn partial_or_lossy_status_never_claims_a_census_test() {
  assert worktree_diff.decode_status(<<" M file":utf8>>, "")
    == Error(worktree_diff.InvalidOutput)
  assert worktree_diff.decode_status(<<32, 77, 32, 255, 0>>, "")
    == Error(worktree_diff.InvalidOutput)
  assert worktree_diff.decode_status(<<" M ../outside\u{0}":utf8>>, "")
    == Error(worktree_diff.InvalidOutput)
  assert worktree_diff.decode_status(<<" M other/file\u{0}":utf8>>, "sub/")
    == Error(worktree_diff.InvalidOutput)
}

pub fn read_policy_preserves_granted_metadata_and_masks_test() {
  let base =
    policy.SandboxPolicy(
      ..policy.workspace_default("/workspace"),
      readable_roots: ["/libraries"],
      writable_roots: ["/workspace", "/repository/.git"],
      protected: ["/workspace/owner.token"],
      mounts: [
        policy.Mount("/toolchain", policy.MountReadWrite, policy.MountRequired),
      ],
    )
  let read = worktree_diff.read_policy(base)
  assert read.writable_roots == []
  assert read.readable_roots == ["/libraries", "/workspace", "/repository/.git"]
  assert read.protected == base.protected
  assert read.mounts
    == [policy.Mount("/toolchain", policy.MountReadOnly, policy.MountRequired)]
  assert read.network == policy.NetworkOff
  assert read.scratch == policy.ScratchTmpfs
  assert read.env_allow == base.env_allow
  assert policy.validate(read) == Ok(Nil)
}

pub fn jailed_git_reports_real_net_changes_and_repository_states_test() {
  use wiring <- worktree_wiring.with_fixture("states")
  let assert Ok(outside) = worktree_diff.capture(wiring)
    as "a directory outside Git has a distinct observation"
  assert outside.repository == worktree_diff.NotRepository
  setup(wiring, ["init", "--quiet"])
  write(wiring, "tracked name\npart.txt", "original\n")
  write(wiring, "undo.txt", "original\n")
  let assert Ok(Nil) =
    simplifile.write_bits(wiring.workspace <> "/binary.dat", <<0, 1, 2>>)
    as "the fixture has a binary original"
  setup(wiring, ["add", "--", "."])

  // An unborn repository compares the current files against empty originals.
  let assert Ok(unborn) = worktree_diff.capture(wiring)
    as "an unborn repository is observable"
  assert unborn.repository == worktree_diff.Unborn
  assert unborn.total == 3
  assert string.contains(
    file(unborn, "tracked name\npart.txt").patch,
    "+original",
  )
  assert file(unborn, "binary.dat").kind == worktree_diff.Binary
  setup(wiring, [
    "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "-c",
    "commit.gpgsign=false", "commit", "--quiet", "-m", "original",
  ])
  let assert Ok(clean) = worktree_diff.capture(wiring)
    as "a committed unchanged workspace is clean"
  assert clean.repository == worktree_diff.Head
  assert clean.entries == []
  assert clean.total == 0
  assert clean.extent == worktree_diff.Complete
  setup(wiring, ["config", "diff.external", "false"])

  // The patch must use HEAD versus current bytes, not index versus current
  // bytes. Separate status preserves the opposite changes that cancel out.
  write(wiring, "tracked name\npart.txt", "staged\n")
  write(wiring, "undo.txt", "staged\n")
  setup(wiring, ["add", "--", "."])
  write(wiring, "tracked name\npart.txt", "final\n")
  write(wiring, "undo.txt", "original\n")
  write(wiring, "-untracked \nname", "addition\n")
  let assert Ok(Nil) =
    simplifile.write_bits(wiring.workspace <> "/binary.dat", <<0, 3, 4>>)
    as "the binary worktree content changes"
  let assert Ok(board) = worktree_diff.capture(wiring)
    as "the broker returns the worktree observation"
  let changed = file(board, "tracked name\npart.txt")
  assert changed.index_status == "M"
  assert changed.worktree_status == "M"
  assert string.contains(changed.patch, "-original")
  assert string.contains(changed.patch, "+final")
  assert !string.contains(changed.patch, "+staged")
  assert file(board, "undo.txt").kind == worktree_diff.NoNetChange
  assert file(board, "binary.dat").kind == worktree_diff.Binary
  assert string.contains(file(board, "-untracked \nname").patch, "+addition")
  assert board.total == 4
  assert board.omitted == 0
}

pub fn detached_head_keeps_peer_repository_identity_test() {
  use wiring <- worktree_wiring.with_fixture("detached-peer")
  setup(wiring, ["init", "--quiet", "--initial-branch=main"])
  write(wiring, "tracked.txt", "body\n")
  commit_fixture(wiring, "baseline")
  setup(wiring, ["checkout", "--detach", "--quiet", "HEAD"])

  let assert json.Object(observation) = worktree_diff.peer_observation(wiring)
    as "the peer observation has a bounded record"
  let assert Ok(json.Object(repository)) =
    list.key_find(observation, "repository")
    as "a detached HEAD still yields repository identity"
  assert list.key_find(repository, "repository_root")
    == Ok(json.String(wiring.workspace))
  assert list.key_find(repository, "common_directory")
    == Ok(json.String(wiring.workspace <> "/.git"))
  assert list.key_find(repository, "branch") == Ok(json.Null)
}

// The baseline is durable before a model can turn a dirty tree into commits.
pub fn committed_history_survives_clean_worktree_and_baseline_reuse_test() {
  use wiring <- worktree_wiring.with_fixture("committed")
  setup(wiring, ["init", "--quiet"])
  write(wiring, "tracked.txt", "before\n")
  commit_fixture(wiring, "before session")
  let assert Ok(opened) = session.open_memory(wiring.clock)
    as "the fixture owns a durable session handle"
  let assert Ok(start) =
    session_git.prepare(opened, "session", wiring.workspace, fn() {
      worktree_diff.starting_revision(wiring)
    })
    as "the initial revision is pinned"
  let assert worktree_diff.Revision(_) = start as "the repository has a HEAD"
  write(wiring, "tracked.txt", "after\n")
  commit_fixture(wiring, "during session")
  let assert Ok(reopened) =
    session_git.prepare(opened, "session", wiring.workspace, fn() {
      worktree_diff.Unavailable("must not replace the original baseline")
    })
    as "reactivation reads the existing record"
  assert reopened == start
  let assert Ok(board) = worktree_diff.capture_since(wiring, reopened)
    as "committed changes are independently observable"
  assert board.total == 0
  assert board.entries == []
  assert string.contains(board.committed.patch, "during session")
  assert !string.contains(board.committed.patch, "before session")
  assert string.contains(board.committed.patch, "-before")
  assert string.contains(board.committed.patch, "+after")

  // A fork cannot borrow another session's history attribution.
  let assert Ok(worktree_diff.Unavailable(_)) =
    session_git.prepare(opened, "fork", wiring.workspace, fn() {
      worktree_diff.Empty
    })
    as "a mismatched durable identity is unavailable"
  let assert Ok(Nil) = session.close(opened) as "the fixture closes its store"
  Nil
}

pub fn unborn_session_commits_are_bounded_and_keep_the_initial_commit_test() {
  use wiring <- worktree_wiring.with_fixture("unborn-committed")
  setup(wiring, ["init", "--quiet"])
  let start = worktree_diff.starting_revision(wiring)
  assert start == worktree_diff.Empty
  write(wiring, "initial.txt", string.repeat("initial line\n", 3000))
  commit_fixture(wiring, "first session commit")
  let assert Ok(board) = worktree_diff.capture_since(wiring, start)
    as "an initially unborn repository includes its first commit"
  assert board.total == 0
  assert string.contains(board.committed.patch, "first session commit")
  assert string.contains(board.committed.patch, "+initial line")
  assert board.committed.extent == worktree_diff.Limited
  assert string.byte_size(board.committed.patch) <= 4096
  assert transfer.encoded_size(
      worktree_diff.to_json(board),
      worktree_diff.board_byte_limit,
    )
    |> is_ok
}

pub fn committed_history_includes_merge_resolution_bytes_test() {
  use wiring <- worktree_wiring.with_fixture("merge-committed")
  setup(wiring, ["init", "--quiet", "--initial-branch=main"])
  write(wiring, "tracked.txt", "before\n")
  commit_fixture(wiring, "before session")
  let start = worktree_diff.starting_revision(wiring)
  setup(wiring, ["checkout", "--quiet", "-b", "side"])
  write(wiring, "tracked.txt", "side\n")
  commit_fixture(wiring, "side change")
  setup(wiring, ["checkout", "--quiet", "main"])
  write(wiring, "main.txt", "main\n")
  commit_fixture(wiring, "main change")
  setup(wiring, [
    "-c",
    "user.name=Fixture",
    "-c",
    "user.email=fixture@example.invalid",
    "merge",
    "--no-ff",
    "--no-commit",
    "side",
  ])

  // Merge commits can contain bytes written only while resolving the merge.
  write(wiring, "tracked.txt", "resolved-only\n")
  commit_fixture(wiring, "merge resolution")
  let assert Ok(board) = worktree_diff.capture_since(wiring, start)
    as "a merged clean tree retains the resolution patch"
  assert board.total == 0
  assert string.contains(board.committed.patch, "+resolved-only")
}

pub fn legacy_session_does_not_guess_its_starting_revision_test() {
  let assert Ok(opened) = session.open_memory(clock.fixed(1000))
    as "the fixture owns a session"
  let assert Ok(_) =
    storage.commit(
      opened.store,
      tx.Tx(
        writes: [
          tx.SetRegister(
            register.FactCustom,
            "prompt/system",
            register.value(json.String("old prompt")),
          ),
        ],
        expected: [tx.Expect(register.FactCustom, "prompt/system", None)],
      ),
    )
    as "this session predates the Git baseline"
  let assert Ok(worktree_diff.Unavailable(reason)) =
    session_git.prepare(opened, "old", "/work", fn() {
      worktree_diff.Revision(string.repeat("a", 40))
    })
    as "the current HEAD cannot establish historical state"
  assert string.contains(reason, "not recorded")
  let assert Ok(Nil) = session.close(opened) as "the store is closed"
  Nil
}

fn commit_fixture(wiring, message) {
  setup(wiring, ["add", "--", "."])
  setup(wiring, [
    "-c",
    "user.name=Fixture",
    "-c",
    "user.email=fixture@example.invalid",
    "-c",
    "commit.gpgsign=false",
    "commit",
    "--quiet",
    "-m",
    message,
  ])
}

pub fn jailed_git_marks_patch_and_file_limits_test() {
  use wiring <- worktree_wiring.with_fixture("limits")
  setup(wiring, ["init", "--quiet"])
  write(wiring, "00-large.txt", string.repeat("line\n", 10_000))
  int.range(from: 1, to: 26, with: Nil, run: fn(_, index) {
    write(wiring, "file-" <> int.to_string(index), "small\n")
  })
  let assert Ok(board) = worktree_diff.capture(wiring)
    as "large workspaces retain a bounded observation"
  assert board.total == 26
  assert board.omitted == board.total - list.length(board.entries)
  assert board.omitted >= 2
  assert board.extent == worktree_diff.Limited
  assert file(board, "00-large.txt").extent == worktree_diff.Limited
  assert string.contains(file(board, "00-large.txt").patch, "+line")
  assert transfer.encoded_size(
      worktree_diff.to_json(board),
      worktree_diff.board_byte_limit,
    )
    |> is_ok
}

// A patch the shared deadline does not reach is omitted from an exact census
// rather than failing the whole observation. The stepping clock advances the
// capture's deadline accounting by 1,334 ms for every Git call it starts, so
// the four probes and the first patch fit inside eight seconds and the second
// patch meets the deadline. Real time barely moves, so each executed call
// still has at least two seconds of wall clock under a loaded host.
pub fn patches_past_the_deadline_are_omitted_from_the_census_test() {
  use wiring <- worktree_wiring.with_fixture("deadline")
  setup(wiring, ["init", "--quiet"])
  write(wiring, "a.txt", "first\n")
  write(wiring, "b.txt", "second\n")
  write(wiring, "c.txt", "third\n")
  let stepped =
    worktree_diff.Wiring(
      ..wiring,
      clock: clock.stepping(from: bootstrap.system_time_ms(), by: 1334),
    )
  let assert Ok(board) = worktree_diff.capture(stepped)
    as "an exhausted deadline during patches still yields a bounded board"
  assert board.total == 3
  assert list.map(board.entries, fn(file) { file.path }) == ["a.txt"]
  assert board.omitted == 2
  assert board.extent == worktree_diff.Limited
  assert string.contains(file(board, "a.txt").patch, "+first")
}

// The capture's guard and the broker's budget read the deadline on
// different clocks. A capture clock twenty seconds behind the broker's
// passes its own guard while the broker, on real time, finds the budget
// already spent. That refusal is the capture's deadline, not a policy
// decision, so a patch call meeting it omits its file. Here the refused
// call is status, which has no census to omit from and so surfaces it.
//
// A patch call cancelled by the budget mid-execution is the other path
// `unreached` accepts. No fixture clock reaches it: the broker would have
// to share the capture's counted clock, so only real time covers it.
pub fn broker_deadline_refusal_is_the_capture_deadline_test() {
  use wiring <- worktree_wiring.with_fixture("broker-deadline")
  setup(wiring, ["init", "--quiet"])
  let behind =
    worktree_diff.Wiring(
      ..wiring,
      clock: clock.fixed(at: bootstrap.system_time_ms() - 20_000),
    )
  assert worktree_diff.capture(behind) == Error(worktree_diff.Deadline)
}

pub fn jailed_git_subtree_and_read_only_capture_test() {
  use wiring <- worktree_wiring.with_fixture("subtree")
  setup(wiring, ["init", "--quiet"])
  let assert Ok(Nil) =
    simplifile.create_directory_all(wiring.workspace <> "/sub dir")
    as "the attached session can be a repository subtree"
  write(wiring, "outside.txt", "outside\n")
  write(wiring, "sub dir/inside\nname", "inside\n")
  let scoped =
    worktree_diff.Wiring(..wiring, workspace: wiring.workspace <> "/sub dir")
  let assert Ok(board) = worktree_diff.capture(scoped)
    as "status identities are relative to the attached subtree"
  assert board.total == 1
  assert file(board, "inside\nname").index_status == "?"

  // The capture policy cannot write into the workspace even when a caller
  // supplies a command whose only purpose is to attempt that write.
  let read = worktree_diff.read_policy(wiring.base_policy)
  let outcome = invoke(wiring, ["touch", "must-not-exist"], read)
  let assert broker.CallExited(report) = outcome.outcome
    as "the denied write still has an execution settlement"
  assert report.code != 0
  assert simplifile.is_file(wiring.workspace <> "/must-not-exist") == Ok(False)
}

fn is_ok(value: Result(a, e)) -> Bool {
  case value {
    Ok(_) -> True
    Error(_) -> False
  }
}

fn file(board: worktree_diff.Board, path: String) -> worktree_diff.File {
  let assert Ok(file) = list.find(board.entries, fn(file) { file.path == path })
    as { "the board retains the exact path " <> string.inspect(path) }
  file
}

fn write(wiring: worktree_diff.Wiring, path: String, text: String) -> Nil {
  let assert Ok(Nil) = simplifile.write(wiring.workspace <> "/" <> path, text)
    as "the fixture controls the workspace bytes"
  Nil
}

fn setup(wiring: worktree_diff.Wiring, arguments: List(String)) -> Nil {
  let result = invoke(wiring, ["git", ..arguments], wiring.base_policy)
  let assert broker.CallExited(report) = result.outcome
    as "repository setup settles through the broker"
  assert report.code == 0
    as { "repository setup failed: " <> string.inspect(result.stderr) }
}

fn invoke(
  wiring: worktree_diff.Wiring,
  arguments: List(String),
  base: policy.SandboxPolicy,
) -> tool.Collected {
  let #(now, _) = clock.read(wiring.clock)
  let #(operation, _) =
    ids.mint_op(ids.generator(wiring.clock, wiring.entropy()))
  let events = process.new_subject()
  let assert Ok(call) =
    wiring.clear_call(
      broker.CallSpec(
        op_id: operation,
        step_id: "fixture",
        base_policy: base,
        requirements: base,
        grants: [],
        response: broker.RefuseNarrowed,
        demand: exec.PlatformEnforcement,
        argv: arguments,
        env: wiring.env,
        cwd: wiring.workspace,
        budget: budget.Budget(1, now + 10_000),
      ),
      events,
      5000,
    )
    as "the fixture clears its jailed command"
  call.stdin(<<>>, True)
  let assert Ok(collected) = tool.collect_events(events, waiting: 15_000)
    as "the fixture's jailed command settles"
  collected
}

// Generated caches must not spend the worktree's file or byte budget. A user
// who deliberately tracks a file in the same directory still sees its edits.
pub fn untracked_runtime_caches_do_not_hide_tracked_changes_test() {
  use wiring <- worktree_wiring.with_fixture("runtime-caches")
  setup(wiring, ["init", "--quiet"])
  let assert Ok(Nil) =
    simplifile.create_directory_all(wiring.workspace <> "/.codemode/cache")
    as "the generated cache directory exists"
  let assert Ok(Nil) =
    simplifile.create_directory_all(wiring.workspace <> "/.blobs")
    as "the generated blob directory exists"
  write(wiring, ".codemode/tracked.txt", "before\n")
  setup(wiring, ["add", "--", "."])
  setup(wiring, [
    "-c",
    "user.name=Fixture",
    "-c",
    "user.email=fixture@example.invalid",
    "-c",
    "commit.gpgsign=false",
    "commit",
    "--quiet",
    "-m",
    "tracked fixture",
  ])
  write(wiring, ".codemode/tracked.txt", "after\n")
  write(wiring, "new-source.txt", "real source\n")
  int.range(from: 1, to: 80, with: Nil, run: fn(_, index) {
    write(wiring, ".codemode/cache/" <> int.to_string(index), "cache\n")
  })
  write(wiring, ".blobs/generated", "blob\n")
  let assert Ok(board) = worktree_diff.capture(wiring)
    as "generated files cannot displace source changes"
  assert board.total == 2
  assert board.omitted == 0
  assert string.contains(file(board, ".codemode/tracked.txt").patch, "+after")
  assert string.contains(file(board, "new-source.txt").patch, "+real source")
}

// A tool home or build tree can hold thousands of untracked files. Each wholly
// untracked directory is one entry drawn without a patch, so the listing stays
// small and the tracked edit is still observed.
pub fn untracked_directories_are_single_entries_test() {
  use wiring <- worktree_wiring.with_fixture("untracked-directories")
  setup(wiring, ["init", "--quiet"])
  write(wiring, "tracked.txt", "before\n")
  setup(wiring, ["add", "--", "."])
  setup(wiring, [
    "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "-c",
    "commit.gpgsign=false", "commit", "--quiet", "-m", "tracked fixture",
  ])
  write(wiring, "tracked.txt", "after\n")
  write(wiring, "loose.txt", "loose\n")
  list.each([".cache", ".crush", "vendor/deep/er"], fn(directory) {
    let assert Ok(Nil) =
      simplifile.create_directory_all(wiring.workspace <> "/" <> directory)
      as "the untracked directory exists"
    int.range(from: 1, to: 1000, with: Nil, run: fn(_, index) {
      write(
        wiring,
        directory <> "/generated-file-with-a-long-name-" <> int.to_string(index),
        "x\n",
      )
    })
  })
  let assert Ok(board) = worktree_diff.capture(wiring)
    as "thousands of untracked files do not fail the board"
  assert board.total == 5
  assert board.omitted == 0
  assert board.extent == worktree_diff.Complete
  assert string.contains(file(board, "tracked.txt").patch, "+after")
  assert string.contains(file(board, "loose.txt").patch, "+loose")
  let cache = file(board, ".cache/")
  assert cache.kind == worktree_diff.MetadataOnly
  assert cache.patch == ""
  assert file(board, "vendor/").kind == worktree_diff.MetadataOnly
}

// A thread that writes its design into a new folder has written a document
// somebody will open, and a line that says only `docs/` names nothing to open.
pub fn a_small_new_folder_lists_its_files_test() {
  use wiring <- worktree_wiring.with_fixture("untracked-small-folder")
  setup(wiring, ["init", "--quiet"])
  write(wiring, "tracked.txt", "before\n")
  setup(wiring, ["add", "--", "."])
  setup(wiring, [
    "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "-c",
    "commit.gpgsign=false", "commit", "--quiet", "-m", "tracked fixture",
  ])
  let folder = fn(name) {
    let assert Ok(Nil) =
      simplifile.create_directory_all(wiring.workspace <> "/" <> name)
      as "the folder exists"
    Nil
  }
  let fill = fn(name, count) {
    int.range(from: 0, to: count, with: Nil, run: fn(_, index) {
      write(wiring, name <> "/file-" <> int.to_string(index), "x\n")
    })
  }
  folder("docs/plans")
  write(wiring, "docs/overview.md", "# Overview\n")
  write(wiring, "docs/plans/retry.md", "# Retry\n")

  // Twelve files are opened and thirteen are not, whatever stands beside them.
  folder("twelve")
  fill("twelve", 12)
  folder("thirteen")
  fill("thirteen", 13)

  let assert Ok(board) = worktree_diff.capture(wiring) as "the board is read"
  assert string.contains(file(board, "docs/overview.md").patch, "+# Overview")
  assert string.contains(file(board, "docs/plans/retry.md").patch, "+# Retry")
  assert file(board, "thirteen/").kind == worktree_diff.MetadataOnly
  assert board.total == 15
}

// A listing of loose files longer than the status bound is cut at a whole
// record. The board is limited, not failed, and the tracked edit survives.
pub fn an_oversized_untracked_listing_degrades_the_board_test() {
  use wiring <- worktree_wiring.with_fixture("untracked-oversized")
  setup(wiring, ["init", "--quiet"])
  write(wiring, "tracked.txt", "before\n")
  setup(wiring, ["add", "--", "."])
  setup(wiring, [
    "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "-c",
    "commit.gpgsign=false", "commit", "--quiet", "-m", "tracked fixture",
  ])
  write(wiring, "tracked.txt", "after\n")
  let padding = string.repeat("p", 120)
  int.range(from: 1, to: 2800, with: Nil, run: fn(_, index) {
    write(wiring, padding <> int.to_string(index), "")
  })
  let assert Ok(board) = worktree_diff.capture(wiring)
    as "an oversized untracked listing does not fail the board"
  assert board.extent == worktree_diff.Limited

  // The cut listing holds fewer records than the 2,799 files written.
  assert board.total > 1 && board.total < 2799
  assert string.contains(file(board, "tracked.txt").patch, "+after")
}

// A mass change to tracked files, such as a deleted vendored tree, can push the
// tracked status past its byte bound. The board keeps the whole records that
// fit and reports limited instead of failing.
pub fn an_oversized_tracked_status_degrades_the_board_test() {
  use wiring <- worktree_wiring.with_fixture("tracked-oversized")
  setup(wiring, ["init", "--quiet"])
  let padding = string.repeat("t", 120)
  int.range(from: 1, to: 2800, with: Nil, run: fn(_, index) {
    write(wiring, padding <> int.to_string(index), "before\n")
  })
  write(wiring, "edited.txt", "before\n")
  setup(wiring, ["add", "--", "."])
  setup(wiring, [
    "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "-c",
    "commit.gpgsign=false", "commit", "--quiet", "-m", "tracked fixture",
  ])
  int.range(from: 1, to: 2800, with: Nil, run: fn(_, index) {
    write(wiring, padding <> int.to_string(index), "after\n")
  })
  let assert Ok(board) = worktree_diff.capture(wiring)
    as "an oversized tracked status does not fail the board"
  assert board.extent == worktree_diff.Limited
  assert board.total > 1 && board.total < 2799
  assert board.entries != []
}

// A session whose workspace is a linked worktree under a hidden directory, as
// Claude Code makes them (`<repo>/.claude/worktrees/<name>`), has a `.git`
// that is a file naming metadata outside the workspace. The observation must
// still be the workspace's own: its changes since the commit the worktree was
// made at, through the same jailed Git, with the metadata directories admitted
// the way the daemon admits them.
pub fn a_linked_worktree_under_a_hidden_directory_is_observed_test() {
  use main <- worktree_wiring.with_fixture("linked-main")
  setup(main, ["init", "--quiet"])
  write(main, "tracked.txt", "original\n")
  setup(main, ["add", "--", "."])
  setup(main, [
    "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "-c",
    "commit.gpgsign=false", "commit", "--quiet", "-m", "original",
  ])
  setup(main, ["worktree", "add", "--quiet", "--detach", ".claude/worktrees/x"])
  let assert Ok(linked) =
    bootstrap.canonical_directory(main.workspace <> "/.claude/worktrees/x")
    as "the linked worktree exists"
  let assert Ok(dot_git) = simplifile.read(linked <> "/.git")
    as "a linked worktree's .git is a file"
  assert string.starts_with(dot_git, "gitdir: ")

  let assert Ok(here) = simplifile.current_directory()
    as "the test runner has a package working directory"
  let assert Ok(repository) = bootstrap.canonical_directory(here <> "/../..")
    as "the source repository locates the built helper"
  worktree_wiring.serve_workspace(repository, linked, fn(wiring) {
    write(wiring, "tracked.txt", "edited by a shell command\n")
    write(wiring, "added.txt", "new\n")

    let assert Ok(board) = worktree_diff.capture(wiring)
      as "a linked worktree is observable"
    assert board.repository == worktree_diff.Head
    assert board.total == 2
    assert string.contains(file(board, "tracked.txt").patch, "+edited by")
    assert string.contains(file(board, "added.txt").patch, "+new")
  })
}

// A wiring that reaches no broker: the clearing function is the fake the
// test passes, and the clock is the one the test chooses, so the deadline
// the capture computes, and therefore the wait it asks for, is exact.
fn fake_wiring(
  clear: clear_call.ClearCall,
  wall: clock.Clock,
) -> worktree_diff.Wiring {
  worktree_diff.Wiring(
    workspace: "/fixture",
    clear_call: clear,
    base_policy: policy.workspace_default("/fixture"),
    clock: wall,
    demand: exec.BestEffort,
    env: [#("PATH", "/usr/bin:/bin")],
    entropy: fn() { 117 },
    git: "/fixture/git",
  )
}

fn git_exited(code: Int) -> broker.CallOutcome {
  broker.CallExited(exec.ExecResult(
    code:,
    signal: 0,
    stdout_bytes: 0,
    stderr_bytes: 0,
    stdout_truncated: False,
    stderr_truncated: False,
    enforcement: [],
    degraded: False,
    wall_ms: 4,
    timed_out: False,
    cancelled: False,
  ))
}

/// The starting-revision probe reaches Git only through the function it was
/// handed: each of its two calls is cleared with the fixed argv, the
/// workspace as cwd and a wait equal to the capture's remaining deadline,
/// and the scripted settlements are what the probe decodes.
pub fn the_observation_clears_through_the_function_it_was_given_test() {
  let probe = process.new_subject()
  let revision = string.repeat("ab", 20)
  let clear =
    fake_clear_call.answering(probe, fn(spec) {
      let output = case list.last(spec.argv) {
        Ok("--is-inside-work-tree") -> "true\n"
        _ -> revision <> "\n"
      }
      [
        broker.CallOutput(
          framing.Stdout,
          bit_array.from_string(output),
          string.byte_size(output),
          False,
        ),
        broker.CallSettled(git_exited(0)),
      ]
    })
  let wiring = fake_wiring(clear, clock.fixed(at: 2_000_000))

  assert worktree_diff.starting_revision(wiring)
    == worktree_diff.Revision(revision)

  let assert Ok(fake_clear_call.Cleared(first, waiting)) =
    process.receive(probe, 100)
    as "the inside-work-tree probe is cleared"
  assert list.last(first.argv) == Ok("--is-inside-work-tree")
  assert first.cwd == "/fixture"
  assert first.step_id == "worktree-observation"
  assert first.grants == []
  assert waiting == worktree_diff.capture_timeout_ms
  assert process.receive(probe, 100) == Ok(fake_clear_call.StdinFinal(<<>>))

  let assert Ok(fake_clear_call.Cleared(second, _)) =
    process.receive(probe, 100)
    as "the HEAD probe is cleared"
  assert list.drop(second.argv, list.length(second.argv) - 4)
    == ["rev-parse", "--verify", "--quiet", "HEAD"]
  assert process.receive(probe, 100) == Ok(fake_clear_call.StdinFinal(<<>>))
}

/// A baseline probe that fails stores its reason in `session/git-start`, and
/// over the tunnel the reason's diagnostic is the executor's text, so it is
/// clipped to 512 characters however long the executor made it
/// (protocol-change/117).
pub fn a_failed_baseline_probe_stores_a_clipped_reason_test() {
  let probe = process.new_subject()
  let long = string.repeat("x", 20_000)
  let clear =
    fake_clear_call.answering(probe, fn(_spec) {
      [
        broker.CallOutput(
          framing.Stderr,
          bit_array.from_string(long),
          string.byte_size(long),
          False,
        ),
        broker.CallSettled(git_exited(1)),
      ]
    })
  let wiring = fake_wiring(clear, clock.fixed(at: 2_000_000))

  let assert worktree_diff.Unavailable(reason) =
    worktree_diff.starting_revision(wiring)
    as "a failed probe is unavailable"
  assert string.starts_with(reason, "Git exited 1: xxx")
  assert string.byte_size(reason) <= 1024
}

/// A Git call that never settles ends the capture's bounded wait with
/// `NoSettlement`, and the capture cancels through the handle it was given.
/// The stepping clock leaves 100 ms of the deadline when the status call
/// starts, so the wait is that plus the settlement grace.
pub fn a_git_call_that_never_settles_is_cancelled_through_the_handle_test() {
  let probe = process.new_subject()
  let clear = fake_clear_call.answering(probe, fn(_spec) { [] })
  let step = worktree_diff.capture_timeout_ms - 100
  let wiring = fake_wiring(clear, clock.stepping(from: 3_000_000, by: step))

  assert worktree_diff.capture(wiring) == Error(worktree_diff.NoSettlement)

  let assert Ok(fake_clear_call.Cleared(spec, waiting)) =
    process.receive(probe, 100)
    as "the status call was cleared first"
  assert list.contains(spec.argv, "status")
  assert process.receive(probe, 100) == Ok(fake_clear_call.StdinFinal(<<>>))
  assert process.receive(probe, 100) == Ok(fake_clear_call.Cancelled)

  // The deadline is the capture clock's reading plus the shared timeout.
  assert spec.budget.deadline_ms == 3_000_000 + worktree_diff.capture_timeout_ms
  assert waiting == 100
}

// --- executor text kept bounded (protocol-change/117) ----------------------------

/// Text an executor chooses: megabytes of one letter, and one letter carrying
/// a million combining accents, which is one grapheme cluster that a slice by
/// graphemes would walk in full.
fn hostile_texts() -> List(String) {
  [string.repeat("x", 3_000_000), "a" <> string.repeat("\u{0301}", 1_000_000)]
}

/// A clearing function that refuses every call with `text` as its reason.
fn refusing_with(text: String) -> clear_call.ClearCall {
  fn(_spec, _events, _waiting) {
    Error(broker.InvalidPolicy(policy.RelativePath(text)))
  }
}

/// A clearing function whose every call settles as a helper refusal carrying
/// `text`.
fn failing_with(text: String) -> clear_call.ClearCall {
  let probe = process.new_subject()
  fake_clear_call.answering(probe, fn(_spec) {
    [broker.CallSettled(broker.CallFailed(exec.RefusedByHelper("e", text)))]
  })
}

// The baseline stores the reason and the peer view publishes it as a fact, so
// a refusal or a failure the executor describes at frame size ends as bounded
// text on both, whatever the text is made of.
pub fn executor_text_is_bounded_in_the_baseline_and_the_peer_fact_test() {
  list.each(hostile_texts(), fn(text) {
    list.each([refusing_with(text), failing_with(text)], fn(clear) {
      let wiring = fake_wiring(clear, clock.fixed(at: 2_000_000))
      let assert worktree_diff.Unavailable(reason) =
        worktree_diff.starting_revision(wiring)
        as "a refused probe is unavailable"
      assert string.byte_size(reason) <= 1024
      let fact = json.to_string(worktree_diff.peer_observation(wiring))
      assert string.contains(fact, "unavailable")
      assert string.byte_size(fact) <= 2048
    })
  })
}
