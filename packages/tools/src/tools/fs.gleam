//// The filesystem tools: `fs_read`, `fs_write`, and `fs_edit`, plus
//// the production `FileSystem` seam and workspace path discipline.
////
//// `fs_read` renders hashline-anchored windows (`line:anchor|text`)
//// with the total line count and the whole-file digest, so edits can
//// reference exact content. PNG, JPEG, GIF, and WebP reads instead return
//// image blocks for the configured vision route; `fs_edit` applies a multi-hunk
//// anchor-checked, digest-bound plan and rejects any staleness with
//// fresh anchors for replanning; `fs_write` creates or replaces a
//// whole file. All three resolve paths against the *real* filesystem
//// (`resolve_real`): symlinks are resolved component by component and
//// the resolved path must land under the workspace or an explicitly
//// authorized directory. Outside targets raise an action-bound approval
//// before I/O; a symlink does not provide authority over its target. This is not defense in depth but the sole
//// boundary: these tools run in the harness and never pass through
//// the broker or the kernel jail, so path discipline is entirely
//// their own responsibility. Containment is only half of it: the
//// session base policy's `protected` list — `.git` internals, `.env`,
//// credential files — is enforced for a *jailed* process by bwrap's
//// masks, which these tools never meet, so `fs_write` and `fs_edit`
//// apply it themselves in `resolve_for_write`. Without that, the
//// harness's own tools would hold strictly more filesystem authority
//// than the jail they are supposed to be no wider than, and a written
//// `.git/hooks/post-checkout` is arbitrary code execution outside the
//// jail on the next checkout. Reads are bounded by the same policy
//// (`resolve_readable`): the roots the jail reads under, minus `protected`.
////
//// ## Flow
////
//// `read_tool` → `run_read` → `resolve_invocation` → `resolve_real` → `walk` → `check_under`
////
//// 1. `read_tool_with` registers any virtual `Scheme`s (with `blob_scheme` and
////    `read_blob_scheme` built in for `blob://`); `run_read` decodes the
////    window, then sends a `scheme://` reference to `scheme_outcome` (which
////    renders through `scheme_read_outcome`, `wrap_overbudget_scheme_lines`,
////    `clamp_scheme_window`, and `take_lines_within_bytes`) and every other path to `file_outcome`.
//// 2. `resolve_invocation` asks for approval of the exact target when it lies
////    outside the workspace, then resolves through `resolve_readable` or
////    `resolve_writable` (`carved_blob_roots`, `entry_covers_carved`, and
////    `refuse_protected_except` carve out the blob root under a protected state
////    directory, while `resolve_blob_uri` expands `blob://` references).
//// 3. `resolve_real` is the path discipline: `walk` follows symlinks one
////    component at a time and `check_under` refuses a result outside the root.
//// 4. A read goes on through `read_outcome` (text windows) or `image_outcome`.
////    `read_text` shares the authorization and bounded UTF-8 read for a
////    caller that needs whole source text instead of a rendered window.
//// 5. `run_write` resolves for writing, so the protected-path list applies,
////    and `write_whole` creates parents and writes; `write_outcome` answers.
//// 6. `run_edit` resolves, reads the pre-image with `read_text_file`,
////    applies the digest-bound plan with `hashline.apply`, and writes the
////    result;
////    `edit_outcome` or `apply_error_outcome` answers with fresh anchors.
//// 7. `path_outcome` and `fs_error_outcome` turn refusals into in-band results.
////
//// ## Virtual reads
////
//// A host may register `Scheme` resolvers on `fs_read`. A path containing
//// `://` selects a resolver before any filesystem path processing; an
//// unknown prefix is refused instead of falling back to a file. The
//// resolver receives the calling `Ctx`, so `job://` retains strand
//// ownership, while `cap://` can read only modules admitted by the host's
//// code-mode seams. Virtual text uses the same line window and inline
//// bound but has no edit anchors or digest. An ordinary file read still
//// follows the path-access boundary above and retains image support.
////
//// ## Replay safety
////
//// All three tools declare `replay: Safe`:
////
//// - `fs_read` is a read.
//// - `fs_write` is idempotent: re-running writes the same bytes to the
////   same path.
//// - `fs_edit` is bound by its digest: the plan carries the digest of
////   the exact content it was planned against, and `hashline.apply`
////   rejects any other content — including the plan's own output, and
////   including content where an identical sibling line shifted into a
////   referenced position (which defeats per-line anchors alone). A
////   crash replay therefore either repeats an edit that never landed
////   (the pre-image is intact, the edit applies exactly as intended)
////   or fails in-band as stale — it cannot double-apply. The residual
////   window is a digest collision between the pre- and post-image,
////   which requires equal byte length and equal FNV-64 (see
////   `tools/hashline`): impossible in practice by accident, and
////   deliberate construction gains nothing — the caller already holds
////   arbitrary write access to the same file through this very tool.

import broker/policy
import core/json.{type JsonValue}
import core/message.{ToolResultImage}
import core/path_segments
import gleam/bit_array
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import simplifile
import tools/blob
import tools/directory_access
import tools/hashline
import tools/internal/ffi_path
import tools/tool.{type Ctx, type FileSystem, type FsError, type ToolOutcome}

/// Default number of lines an `fs_read` without `limit` returns.
pub const default_read_lines = 2000

/// Files larger than this many bytes are refused by `fs_read` (the
/// large-file guard): the whole file must be decoded to window it, so
/// unboundedly large files are read with jailed shell tools instead.
pub const max_read_bytes = 8_388_608

/// Why a path was rejected before any read or write.
pub type PathError {
  /// The path argument was empty.
  EmptyPath

  /// The path resolves outside the workspace root.
  EscapesWorkspace(path: String)

  /// The path could not be resolved against the real filesystem: an
  /// unreadable component, or a symlink chain longer than the
  /// resolution budget (a loop).
  Unresolvable(path: String, reason: String)

  /// The path resolves at or under an entry of the session base
  /// policy's `protected` list, which no write may touch and no read may
  /// open. `protected` carries the entry that matched.
  ProtectedPath(path: String, protected: String)

  /// The session base policy's `protected` list holds a non-absolute
  /// entry, so this write is refused without being judged at all.
  /// `protected` carries the offending entry.
  ///
  /// A relative entry is a misconfiguration rather than a path, and it
  /// cannot be interpreted: `normalize` would root it at `/`, where it
  /// covers nothing and every write sails past. The jail refuses the
  /// same policy loudly (`broker/policy.validate` answers
  /// `RelativePath`), so the harness must not be the door that quietly
  /// stays open — a `protected` list the jail will not accept must not
  /// be one the harness silently ignores.
  ProtectionMisconfigured(path: String, protected: String)

  /// A read resolves at or under a root the jail replaces with its own
  /// (`broker/policy.jail_replaced_roots`: `/proc`, `/dev`, `/tmp`) and
  /// outside the session workspace. A jailed process never sees the host's
  /// version of that path, so a native read of it would show what no tool
  /// is meant to. `root` carries the replaced root that matched.
  JailReplaced(path: String, root: String)
}

/// The production `FileSystem` seam, backed by simplifile.
pub fn real_filesystem() -> FileSystem {
  tool.FileSystem(
    read: fn(path) {
      simplifile.read_bits(path)
      |> result.map_error(map_file_error(path, _))
    },
    write: fn(path, bytes) {
      simplifile.write_bits(path, bytes)
      |> result.map_error(map_file_error(path, _))
    },
    create_directory_all: fn(path) {
      simplifile.create_directory_all(path)
      |> result.map_error(map_file_error(path, _))
    },
    is_file: fn(path) {
      simplifile.is_file(path)
      |> result.map_error(map_file_error(path, _))
    },
    read_link: fn(path) {
      ffi_path.read_link(path)
      |> result.map_error(fn(reason) { tool.FsFailure(path:, reason:) })
    },
    // `simplifile.rename` is `file:rename/2`, which is `rename(2)`: an
    // atomic replace within one filesystem, and an error rather than a
    // silent copy across two. The error is reported against the
    // destination, which is the path a caller was trying to establish.
    rename: fn(from, to) {
      simplifile.rename(at: from, to:)
      |> result.map_error(map_file_error(to, _))
    },
  )
}

/// Maps a `simplifile.FileError` to a tool-facing `FsError`.
///
/// simplifile's error vocabulary is the POSIX errno list — genuinely
/// open-ended for our purposes, so the catch-all is deliberate.
fn map_file_error(path: String, error: simplifile.FileError) -> FsError {
  case error {
    simplifile.Enoent -> tool.FsNotFound(path:)
    simplifile.Eacces -> tool.FsPermissionDenied(path:)
    other -> tool.FsFailure(path:, reason: simplifile.describe_error(other))
  }
}

/// Resolves a tool-supplied path under the workspace root **lexically**
/// only: relative paths join under the root, `.` and `..` segments
/// collapse textually, and any result outside the root is rejected. No
/// symlink is resolved, so this is *not* a containment boundary on a
/// real filesystem — a symlink inside the workspace can point anywhere.
/// It is sufficient only where symlinks cannot betray it: for paths
/// handed to *jailed* executions (`grep`, where the kernel jail owns
/// containment) and for tests over filesystems without symlinks. The
/// harness-side fs tools use `resolve_real` instead.
///
/// ## Examples
///
/// ```gleam
/// assert fs.resolve_path("/work", "src/main.gleam")
///   == Ok("/work/src/main.gleam")
/// ```
///
/// ```gleam
/// assert fs.resolve_path("/work", "../etc/passwd")
///   == Error(fs.EscapesWorkspace("../etc/passwd"))
/// ```
///
pub fn resolve_path(
  workspace workspace: String,
  path path: String,
) -> Result(String, PathError) {
  let root = strip_trailing_slash(workspace)

  // Lexically resolve the path against the workspace root.
  case path {
    "" -> Error(EmptyPath)
    "/" <> _ -> check_under(root, normalize(path), path)
    _ -> check_under(root, normalize(root <> "/" <> path), path)
  }
}

/// How many symlinks one resolution may follow before it is treated as
/// a loop (mirrors the kernel's `ELOOP` discipline).
pub const max_link_follows = 40

/// Resolves a tool-supplied path under the workspace root against the
/// **real** filesystem — the resolution the harness-side fs tools
/// trust, since they run outside every jail. Relative paths join under
/// the root; then both the root and the candidate are walked component
/// by component through `read_link`: symlinks are replaced by their
/// targets (POSIX order — a link is resolved *before* a following
/// `..`), `.`/`..` collapse against the resolved prefix, and
/// components past the deepest existing ancestor are kept verbatim
/// (they cannot be symlinks — nothing exists there). The fully
/// resolved candidate must land under the fully resolved root; the
/// returned path is the resolved one, so subsequent reads and writes
/// traverse no symlink at all. A symlinked workspace root works: the
/// root resolves once and containment compares resolved to resolved.
///
/// This closes the lexical hole: a symlink planted inside the
/// workspace (checked into a repo, or written by a jailed process) and
/// pointing outside it is rejected, dangling symlinks included — a
/// write through `link -> /outside/absent` would land outside, so the
/// link is resolved to its target and the target fails containment.
///
/// **Resolution is point-in-time.** What comes back is where the path
/// led when it was walked, and the caller then reads or writes that
/// resolved path — so a mutator running *concurrently* inside the
/// workspace (a jailed `proc.run`, another code-mode program, the user's
/// own editor) can interpose a symlink between the resolve and the
/// write. Returning the resolved path rather than the original narrows
/// the window to a component that was verified not to be a link, which
/// is why every caller writes to the return value and never to its own
/// argument, but it does not close it. The jail does not share this
/// window at all: bwrap's mounts and masks are established before the
/// payload runs and are properties of a namespace rather than of a
/// lookup, so nothing the workspace does afterwards moves them.
///
/// ## Examples
///
/// ```gleam
/// // With /work/link -> /etc on disk:
/// assert fs.resolve_real(filesystem, "/work", "link/passwd")
///   == Error(fs.EscapesWorkspace("link/passwd"))
/// ```
///
pub fn resolve_real(
  filesystem filesystem: FileSystem,
  workspace workspace: String,
  path path: String,
) -> Result(String, PathError) {
  let root = strip_trailing_slash(workspace)

  // Lexically resolve the path against the workspace root.
  case path {
    "" -> Error(EmptyPath)
    _ -> {
      // Determine the absolute candidate path before symlink resolution.
      let joined = case path {
        "/" <> _ -> path
        _ -> root <> "/" <> path
      }

      use real_root <- result.try(
        walk(filesystem, root)
        |> result.map_error(Unresolvable(path:, reason: _)),
      )
      use resolved <- result.try(
        walk(filesystem, joined)
        |> result.map_error(Unresolvable(path:, reason: _)),
      )
      check_under(real_root, resolved, path)
    }
  }
}

/// Resolves a path for a **read** against the session's composed read
/// policy: the workspace, every root in `base.readable_roots`, and nothing
/// that `base.protected` covers.
///
/// `base` is the same `SandboxPolicy` value a jailed process is built from,
/// already widened by session additions and approved grants
/// (`directory_access.widen`). That is the point of taking a policy rather
/// than a list of roots: under the default host reads the policy's readable
/// root is `/`, so a native read and a `bash` command on the same path get
/// the same answer, and under workspace reads the roots are the workspace
/// plus explicit additions, as before. Nothing here branches on the read
/// scope; the roots carry it.
///
/// The `protected` list is checked on the resolved target, as for writes
/// (`resolve_writable_roots`). The jail masks a protected path out of view,
/// so a jailed read of it fails; a native read that succeeded would be wider
/// than the jail it is meant to be no wider than. A grant cannot lift it.
///
/// Roots in `base.readable_roots` are treated as canonical authority and are
/// not followed again; the workspace root is always walked.
///
/// ## Examples
///
/// ```gleam
/// // fs.resolve_readable(filesystem, "/work", policy.workspace_default("/work"), "src/a")
/// ```
pub fn resolve_readable(
  filesystem: FileSystem,
  workspace: String,
  base: policy.SandboxPolicy,
  path: String,
) -> Result(String, PathError) {
  resolve_contained(
    filesystem,
    workspace,
    base.readable_roots,
    base.protected,
    carved_blob_roots(base),
    policy.jail_replaced_roots,
    path,
  )
}

/// `resolve_readable` for a tool that holds a `Ctx`: the session base policy
/// widened by this invocation's directory additions and consumed grants.
///
/// ## Examples
///
/// ```gleam
/// // fs.resolve_for_read(ctx, "../sibling/README.md")
/// ```
pub fn resolve_for_read(ctx: Ctx, path: String) -> Result(String, PathError) {
  resolve_readable(ctx.filesystem, ctx.workspace, readable_policy(ctx), path)
}

/// Expands a `blob://<ref>` URI to its path under `blob_root`, leaving
/// ordinary filesystem paths unchanged and refusing malformed blob
/// references or unknown URI schemes.
///
/// ## Examples
///
/// ```gleam
/// assert fs.resolve_blob_uri("/blobs", "blob://sha256-ab")
///   == Ok("/blobs/sha256-ab")
/// assert fs.resolve_blob_uri("/blobs", "src/main.gleam")
///   == Ok("src/main.gleam")
/// ```
///
pub fn resolve_blob_uri(
  blob_root: String,
  path: String,
) -> Result(String, PathError) {
  case string.split_once(path, on: "://") {
    Error(Nil) -> Ok(path)
    Ok(#("blob", reference)) ->
      case blob.valid_ref(reference) {
        True -> Ok(blob.ref_path(normalize(blob_root), reference))
        False ->
          Error(Unresolvable(
            path:,
            reason: "blob reference must be a sha256-<hex> content address",
          ))
      }
    Ok(#(scheme, _)) ->
      Error(Unresolvable(
        path:,
        reason: "unsupported scheme `" <> scheme <> "://`",
      ))
  }
}

// The policy a native read is judged against. The widening is idempotent, so
// a base that `client/wiring.run_tool` already widened with the session's
// additions is not widened twice into anything different; what this adds is
// the grants consumed by this one call.
//
// The blob store is the harness's own, kept in the daemon's state and so
// outside the workspace, and the transcript names its entries by path for
// `fs_read` to open. It is added as a readable root here, whatever the base
// policy's read scope says, because this policy gates the harness's own read
// and no jail is handed the root. Only reads compose with this policy:
// `writable_roots` is untouched, and the write path judges the unmodified
// `protected` list, so reading the store does not make it writable.
/// Composes the session's base read policy with approved directory grants
/// and the exempt blob root.
fn readable_policy(ctx: Ctx) -> policy.SandboxPolicy {
  let widened =
    directory_access.widen(
      ctx.base_policy,
      directory_access.approved(ctx.directory_access, ctx.grants),
    )
  exempting_blob_root(widened, ctx.blob_root)
}

/// The read policy with the session's blob root taken off the protected
/// list. This is the one protected entry a native read may open.
///
/// Blobs are the harness's own output to the model: an overflowed tool result
/// carries a ref the model is told to read with `fs_read`. Protection exists
/// so nothing can write behind a content hash, and it was never meant to hide
/// them. Only reads call this. Writes judge the unmodified list, so a write
/// into the blob root stays refused, and every other protected entry,
/// including one reached through a symlink, stays refused on reads.
///
/// ## Examples
///
/// ```gleam
/// // fs.exempting_blob_root(base, "/work/.blobs").protected
/// ```
pub fn exempting_blob_root(
  base: policy.SandboxPolicy,
  blob_root: String,
) -> policy.SandboxPolicy {
  let blobs = normalize(blob_root)
  let mount =
    policy.Mount(
      path: blobs,
      access: policy.MountReadOnly,
      requirement: policy.MountOptional,
    )
  policy.SandboxPolicy(
    ..base,
    readable_roots: list.unique([blobs, ..base.readable_roots]),
    protected: list.filter(base.protected, fn(entry) {
      normalize(entry) != blobs
    }),
    mounts: [mount, ..base.mounts],
  )
}

/// Applies the same write protection to every explicitly authorized root.
///
/// ## Examples
///
/// ```gleam
/// // fs.resolve_writable_roots(filesystem, "/work", ["/sibling"], [], path)
/// ```
pub fn resolve_writable_roots(
  filesystem: FileSystem,
  workspace: String,
  roots: List(String),
  protected: List(String),
  path: String,
) -> Result(String, PathError) {
  resolve_contained(filesystem, workspace, roots, protected, [], [], path)
}

// The one containment check behind reads and writes: the protected list must
// be usable, the resolved target must lie under the workspace or a root, and
// no protected entry may cover it. Reads and writes differ only in which
// roots they pass, so neither can acquire a check the other lacks.
/// Validates protection and containment of a target path under authorized roots.
fn resolve_contained(
  filesystem: FileSystem,
  workspace: String,
  roots: List(String),
  protected: List(String),
  carved: List(String),
  replaced: List(String),
  path: String,
) -> Result(String, PathError) {
  use _ <- result.try(all_absolute(protected, path))
  resolve_within(
    filesystem,
    workspace,
    roots,
    protected,
    carved,
    replaced,
    path,
  )
}

// Resolves a path against the real filesystem, refuses it if a protected
// entry covers it, and requires it to land under the workspace or one of the
// roots, which are already canonical authority and so are not followed again
// if a host later replaces one with a symlink.
//
// Protection is judged before containment so that a protected path outside
// the roots is reported as protected, which no grant lifts, and not as merely
// outside, which a grant would appear to fix.
/// Resolves a path against the filesystem, verifying protection and containment.
fn resolve_within(
  filesystem: FileSystem,
  workspace: String,
  roots: List(String),
  protected: List(String),
  carved: List(String),
  replaced: List(String),
  path: String,
) -> Result(String, PathError) {
  use <- bool.guard(path == "", Error(EmptyPath))

  // Prefix relative paths with the workspace directory.
  let joined = case path {
    "/" <> _ -> path
    _ -> workspace <> "/" <> path
  }

  use real_root <- result.try(
    walk(filesystem, workspace)
    |> result.map_error(Unresolvable(path:, reason: _)),
  )
  use resolved <- result.try(
    walk(filesystem, joined)
    |> result.map_error(Unresolvable(path:, reason: _)),
  )

  use _ <- result.try(refuse_protected_except(
    filesystem,
    protected,
    carved,
    path,
    resolved,
  ))
  use _ <- result.try(refuse_replaced(
    filesystem,
    replaced,
    real_root,
    path,
    resolved,
  ))

  // Containment is checked on the resolved target, never the input spelling.
  case
    list.any([real_root, ..roots], fn(root) {
      result.is_ok(check_under(root, resolved, path))
    })
  {
    True -> Ok(resolved)
    False -> Error(EscapesWorkspace(path:))
  }
}

/// Every form a protected entry can take on a resolved path: its lexical
/// form and its real-filesystem form, as `covers_target` compares both.
///
/// For a walker that tests many paths against one list. Resolving each
/// entry once up front keeps a search of twenty thousand files from
/// resolving the same few entries twenty thousand times.
///
/// ## Examples
///
/// ```gleam
/// // fs.protected_forms(filesystem, ["/work/.blobs"]) == ["/work/.blobs"]
/// ```
pub fn protected_forms(
  filesystem: FileSystem,
  protected: List(String),
) -> List(String) {
  list.flat_map(protected, fn(entry) {
    let lexical = normalize(entry)
    [lexical, walk(filesystem, lexical) |> result.unwrap(or: lexical)]
  })
  |> list.unique
}

/// Refuses a resolved read target that any protected entry covers. Public
/// for a caller that resolves a final component by hand, as `search.stat`
/// does so as to report a symlink as a link.
///
/// ## Examples
///
/// ```gleam
/// // fs.refuse_protected_read(filesystem, protected, "a", "/work/.blobs/a")
/// ```
pub fn refuse_protected_read(
  filesystem: FileSystem,
  protected: List(String),
  path: String,
  resolved: String,
) -> Result(String, PathError) {
  use _ <- result.try(all_absolute(protected, path))
  refuse_protected_except(filesystem, protected, [], path, resolved)
}

/// Refuses a resolved read target under `reads.protected`, honouring any
/// carved-out blob roots recorded on `reads` by `exempting_blob_root`.
///
/// ## Examples
///
/// ```gleam
/// // fs.refuse_protected_read_in(filesystem, reads, "a", "/state/workspaces/s1/blobs/a")
/// ```
pub fn refuse_protected_read_in(
  filesystem: FileSystem,
  reads: policy.SandboxPolicy,
  path: String,
  resolved: String,
) -> Result(String, PathError) {
  use _ <- result.try(all_absolute(reads.protected, path))
  refuse_protected_except(
    filesystem,
    reads.protected,
    carved_blob_roots(reads),
    path,
    resolved,
  )
}

/// Refuses a resolved read target under a root the jail replaces, unless it is
/// under the workspace. The lexical and the real form of each root are both
/// compared, so macOS `/tmp` -> `/private/tmp` is covered. An empty `replaced`
/// is a write, which has no such rule: a write outside the workspace is
/// already refused.
fn refuse_replaced(
  filesystem: FileSystem,
  replaced: List(String),
  workspace_real: String,
  path: String,
  resolved: String,
) -> Result(String, PathError) {
  case check_under(workspace_real, resolved, path) {
    Ok(_) -> Ok(resolved)
    Error(_) ->
      case list.find(replaced, covers_target(filesystem, _, resolved)) {
        Error(Nil) -> Ok(resolved)
        Ok(root) -> Error(JailReplaced(path:, root:))
      }
  }
}

/// The entries a directory walk must not enter: the protected entries and
/// jail-replaced roots that do not cover the walk's own (already resolved)
/// root. A walk rooted inside a workspace that lives under `/tmp` or inside a
/// carved-out blob root keeps working; a walk from `/` skips `/proc`, `/dev`,
/// `/tmp`, and every protected entry.
///
/// ## Examples
///
/// ```gleam
/// // fs.walk_exclusions(filesystem, [], "/") == ["/proc", "/dev", "/tmp"]
/// ```
pub fn walk_exclusions(
  filesystem: FileSystem,
  protected: List(String),
  search_root: String,
) -> List(String) {
  list.append(
    list.filter(protected, fn(entry) {
      !covers_target(filesystem, entry, search_root)
    }),
    list.filter(policy.jail_replaced_roots, fn(root) {
      !covers_target(filesystem, root, search_root)
    }),
  )
}

// Refuses a resolved target that any protected entry covers.
/// Refuses targets matching any entry on the protected list.
fn refuse_protected(
  filesystem: FileSystem,
  protected: List(String),
  path: String,
  resolved: String,
) -> Result(String, PathError) {
  refuse_protected_except(filesystem, protected, [], path, resolved)
}

/// Resolves an absolute path against the real filesystem, component by
/// component. The accumulator stack holds resolved components (each
/// verified not to be a symlink, or known missing); `..` pops it, which
/// is sound exactly because no stack entry is a link. Once a component
/// is missing, everything deeper is kept verbatim: nothing can exist —
/// or be a symlink — below a missing component.
fn walk(filesystem: FileSystem, path: String) -> Result(String, String) {
  walk_loop(
    filesystem,
    stack: [],
    remaining: path_segments.split(path),
    missing: False,
    budget: max_link_follows,
  )
}

/// Recursive loop resolving path components and tracking missing prefixes.
fn walk_loop(
  filesystem: FileSystem,
  stack stack: List(String),
  remaining remaining: List(String),
  missing missing: Bool,
  budget budget: Int,
) -> Result(String, String) {
  // Process each path segment against the accumulated resolved stack.
  case remaining {
    [] -> Ok("/" <> string.join(list.reverse(stack), with: "/"))
    ["", ..rest] | [".", ..rest] ->
      walk_loop(filesystem, stack:, remaining: rest, missing:, budget:)
    ["..", ..rest] -> {
      // Pop the parent segment from the stack on relative dot-dot.
      let stack = case stack {
        [] -> []
        [_, ..parent] -> parent
      }

      walk_loop(filesystem, stack:, remaining: rest, missing:, budget:)
    }
    [segment, ..rest] ->
      walk_segment(filesystem, stack, segment, rest, missing, budget)
  }
}

// Resolves one path segment. Inside an already-missing prefix nothing
// can exist below it — so nothing there can be a symlink either — and
// the segment is kept verbatim; otherwise `read_link` tells a plain
// component from a symlink that must be followed.
/// Resolves a single path segment, inspecting symlinks unless missing.
fn walk_segment(
  filesystem: FileSystem,
  stack: List(String),
  segment: String,
  rest: List(String),
  missing: Bool,
  budget: Int,
) -> Result(String, String) {
  // Retain missing segments verbatim; otherwise inspect the filesystem entry.
  case missing {
    True ->
      walk_loop(
        filesystem,
        stack: [segment, ..stack],
        remaining: rest,
        missing: True,
        budget:,
      )
    False -> {
      let candidate =
        "/" <> string.join(list.reverse([segment, ..stack]), with: "/")

      // Query whether candidate is a symlink, missing, or normal file.
      case filesystem.read_link(candidate) {
        Error(error) -> Error(fs_error_text(error))
        Ok(tool.NotALink) ->
          walk_loop(
            filesystem,
            stack: [segment, ..stack],
            remaining: rest,
            missing: False,
            budget:,
          )
        Ok(tool.LinkMissing) ->
          walk_loop(
            filesystem,
            stack: [segment, ..stack],
            remaining: rest,
            missing: True,
            budget:,
          )
        Ok(tool.LinkTarget(target:)) ->
          walk_link_target(filesystem, stack, rest, budget, target)
      }
    }
  }
}

// Follows a resolved symlink target, respecting the loop budget
// (mirrors the kernel's `ELOOP`). An absolute target restarts the
// stack at root; a relative one is appended in front of what
// remained. The segment that named the link is not pushed — it is
// replaced by its target, not kept alongside it.
/// Follows a symlink target, checking loop budget and restarting stack if absolute.
fn walk_link_target(
  filesystem: FileSystem,
  stack: List(String),
  rest: List(String),
  budget: Int,
  target: String,
) -> Result(String, String) {
  // Ensure the link follow budget has not been exhausted.
  case budget < 1 {
    True -> Error("too many symlinks (loop?)")
    False -> {
      let target_segments = path_segments.split(target)

      // Absolute symlink targets reset the accumulated stack to the root.
      let #(stack, remaining) = case target {
        "/" <> _ -> #([], list.append(target_segments, rest))
        _ -> #(stack, list.append(target_segments, rest))
      }

      walk_loop(
        filesystem,
        stack:,
        remaining:,
        missing: False,
        budget: budget - 1,
      )
    }
  }
}

// A short description of a seam error for `Unresolvable`.
/// Formats an `FsError` as descriptive text for unresolvable path errors.
fn fs_error_text(error: FsError) -> String {
  case error {
    tool.FsNotFound(path:) -> "not found: " <> path
    tool.FsPermissionDenied(path:) -> "permission denied: " <> path
    tool.FsFailure(path:, reason:) -> reason <> ": " <> path
  }
}

fn strip_trailing_slash(path: String) -> String {
  case path != "/" && string.ends_with(path, "/") {
    True -> string.drop_end(path, 1)
    False -> path
  }
}

/// Verifies that candidate resolves under the authorized root path.
fn check_under(
  root: String,
  candidate: String,
  original: String,
) -> Result(String, PathError) {
  // Check prefix containment under root.
  let inside = case root {
    "/" -> True
    _ -> candidate == root || string.starts_with(candidate, root <> "/")
  }

  // Return candidate on containment or fail with EscapesWorkspace.
  case inside {
    True -> Ok(candidate)
    False -> Error(EscapesWorkspace(path: original))
  }
}

/// Lexical normalization: collapse `.`, empty segments, and `..`
/// (popping past the filesystem root stays at the root; the caller's
/// under-workspace check rejects the escape).
fn normalize(path: String) -> String {
  let segments =
    path_segments.split(path)
    |> list.fold([], fn(stack, segment) {
      case segment {
        "" | "." -> stack
        ".." ->
          case stack {
            [] -> []
            [_, ..rest] -> rest
          }
        _ -> [segment, ..stack]
      }
    })
  "/" <> string.join(list.reverse(segments), with: "/")
}

// --- protected paths -----------------------------------------------------

/// Resolves a path for a **write**: `resolve_real` for containment, then
/// the session base policy's `protected` list. The single path both
/// `fs_write` and `fs_edit` go through, so neither can acquire authority
/// the other lacks.
///
/// The order is the security property, not a preference. `protected` is
/// checked on the *resolved* path, so a workspace-internal symlink
/// pointing at `.git/config` — checked into a repository, or planted by
/// a jailed process — is caught on what it actually names. Checked
/// before resolution it would be a test of the string the model chose,
/// which is the thing least worth testing.
///
/// **A grant cannot open a protected path.** The escalation vocabulary
/// has no variant for it: `broker/policy.Grant` is
/// `GrantWritableRoot`/`GrantReadableRoot`/`GrantNetwork`/`GrantEnv`/
/// `GrantLimit`/`GrantScratch`, and `apply_grant` never writes the
/// `protected` field. Composition only ever *unions* it
/// (`policy.meet`), so the base list is the whole of it and
/// `Ctx.grants` is deliberately not consulted here.
///
/// **Reads are refused by the same list.** bwrap masks a protected path
/// out of the jail's view entirely, so a jailed process cannot read one
/// either, and `resolve_readable` applies the same check to a native read
/// (ADR-019). The two differ only in which roots they pass.
///
/// **The check is point-in-time, exactly as `resolve_real` is.** The
/// protected entry is tested against where the path led when it was
/// walked; a concurrent workspace mutator can interpose a symlink
/// between this answer and the write that follows it. The window is the
/// same one `resolve_real`'s doc describes and the jail's bwrap masks do
/// not share.
///
/// Public so that anything else in the harness holding write authority
/// over the workspace — a capability bridge servicing `fs.write` for a
/// code-mode program, say — resolves through this function instead of
/// reimplementing half of it. A second implementation is how two
/// enforcement points drift.
pub fn resolve_for_write(ctx: Ctx, path: String) -> Result(String, PathError) {
  let access = directory_access.approved(ctx.directory_access, ctx.grants)
  resolve_writable_roots(
    ctx.filesystem,
    ctx.workspace,
    access.writable,
    ctx.base_policy.protected,
    path,
  )
}

// Native operations know their exact target before reading or writing it.
// Consent grants that canonical target for this call, never its whole parent.
type Intent {
  Reading
  Writing
}

/// Resolves a tool target path, requesting authorization for outside targets.
fn resolve_invocation(
  ctx: Ctx,
  path: String,
  intent: Intent,
) -> Result(String, ToolOutcome) {
  // Expand empty or relative paths against workspace.
  let absolute = case path {
    "" -> ""
    "/" <> _ -> path
    _ -> ctx.workspace <> "/" <> path
  }

  let reads = readable_policy(ctx)
  use workspace <- result.try(
    resolve_real(ctx.filesystem, ctx.workspace, ".")
    |> result.map_error(path_outcome),
  )

  // Resolve the target path for reading or writing.
  use target <- result.try(case intent {
    Reading ->
      resolve_target_for_read(ctx, reads, workspace, absolute)
      |> result.map_error(read_path_outcome)
    Writing ->
      resolve_writable_roots(
        ctx.filesystem,
        "/",
        [],
        ctx.base_policy.protected,
        absolute,
      )
      |> result.try(refuse_replaced(
        ctx.filesystem,
        policy.jail_replaced_roots,
        workspace,
        absolute,
        _,
      ))
      |> result.map_error(path_outcome)
  })

  let access = directory_access.approved(ctx.directory_access, ctx.grants)

  // A read is judged against the roots the jail reads under, so under host
  // reads the target is already inside the base and no approval is asked.
  // A write differs only in its writable roots: the workspace plus explicit
  // additions.
  let readable = [workspace, ..reads.readable_roots]

  // Construct the base policy for the requested intent.
  let base = case intent {
    Reading -> policy.SandboxPolicy(..reads, readable_roots: readable)
    Writing ->
      policy.SandboxPolicy(
        ..ctx.base_policy,
        readable_roots: readable,
        writable_roots: [workspace, ..access.writable],
      )
  }

  // Construct the requested policy with the target added.
  let requested = case intent {
    Reading -> policy.SandboxPolicy(..base, readable_roots: [target])
    Writing ->
      policy.SandboxPolicy(..base, readable_roots: [target], writable_roots: [
        target,
      ])
  }

  use _ <- result.try(
    tool.authorize_policy(ctx, base, requested)
    |> result.map_error(fn(outcome) {
      // Format refusal outcome according to intent.
      let refused = case intent {
        Reading -> read_path_outcome(EscapesWorkspace(path))
        Writing -> path_outcome(EscapesWorkspace(path))
      }

      tool.ToolOutcome(..refused, details: outcome.details)
    }),
  )
  Ok(target)
}

/// The exact target of a native read. It is resolved against the real
/// filesystem from the root, so the approval below judges the canonical path
/// and not the spelling, and it is refused here, before any approval is
/// asked, when a protected entry covers it (no grant lifts a protected path)
/// or when the jail replaces it (the host's version is not what a tool sees).
fn resolve_target_for_read(
  ctx: Ctx,
  reads: policy.SandboxPolicy,
  workspace: String,
  absolute: String,
) -> Result(String, PathError) {
  use resolved <- result.try(resolve_contained(
    ctx.filesystem,
    "/",
    [],
    reads.protected,
    carved_blob_roots(reads),
    [],
    absolute,
  ))
  refuse_replaced(
    ctx.filesystem,
    policy.jail_replaced_roots,
    workspace,
    absolute,
    resolved,
  )
}

/// The same boundary with its seams spelled out, for a caller holding
/// write authority but no `Ctx` — the capability bridge's `fs.write` and
/// `fs.edit` closures. One implementation behind both doors: everything
/// `resolve_for_write`'s doc promises is promised here, because it *is*
/// this function.
pub fn resolve_writable(
  filesystem filesystem: FileSystem,
  workspace workspace: String,
  protected protected: List(String),
  path path: String,
) -> Result(String, PathError) {
  use _ <- result.try(all_absolute(protected, path))
  use resolved <- result.try(resolve_real(filesystem:, workspace:, path:))
  refuse_protected(filesystem, protected, path, resolved)
}

/// Extracts the blob roots `exempting_blob_root` recorded in `mounts` that sit
/// strictly under a protected parent entry (such as `<state_root>/workspaces`).
fn carved_blob_roots(base: policy.SandboxPolicy) -> List(String) {
  list.filter_map(base.mounts, fn(mount) {
    // Only inspect optional read-only mounts.
    case mount.access, mount.requirement {
      policy.MountReadOnly, policy.MountOptional -> {
        let candidate = normalize(mount.path)

        // Retain mount candidate if covered by a protected entry.
        case list.any(base.protected, entry_covers_carved(_, candidate)) {
          True -> Ok(candidate)
          False -> Error(Nil)
        }
      }
      _, _ -> Error(Nil)
    }
  })
}

/// Whether a protected entry is a strict ancestor of `candidate`. An entry that
/// is not absolute is skipped here because `all_absolute` refuses it first.
fn entry_covers_carved(entry: String, candidate: String) -> Bool {
  // Only absolute entries can cover a candidate.
  case string.starts_with(entry, "/") {
    False -> False
    True -> {
      let normalized = normalize(entry)
      normalized != candidate
      && policy.covers(root: normalized, path: candidate)
    }
  }
}

/// Refuses a resolved target covered by `protected`, unless the target lies
/// inside a carved-out `blob_root` that sits strictly under that protected entry.
fn refuse_protected_except(
  filesystem: FileSystem,
  protected: List(String),
  carved: List(String),
  path: String,
  resolved: String,
) -> Result(String, PathError) {
  let blocking =
    list.find(protected, fn(entry) {
      covers_target(filesystem, entry, resolved)
      && !list.any(carved, fn(exempt) {
        covers_target(filesystem, entry, exempt)
        && covers_target(filesystem, exempt, resolved)
      })
    })

  // Refuse if covered by a non-exempt protected entry.
  case blocking {
    Error(Nil) -> Ok(resolved)
    Ok(entry) -> Error(ProtectedPath(path:, protected: entry))
  }
}

// The `protected` list is checked for absoluteness *before* the target is
// resolved, and a relative entry refuses the write outright.
//
// This fails closed on purpose, and the alternative is what was here
// before: `covers_target` normalizes an entry, `normalize` roots a
// relative one at `/`, and `".git"` therefore became `"/.git"` — an entry
// covering nothing inside any workspace, so every write it was meant to
// refuse went through. The jail does not have this hole: the same policy
// reaches `broker/policy.validate` as a `RelativePath` error and the
// clearance is refused. An operator who writes `protected: [".git"]`
// must not get a jail that refuses and a harness that permits.
//
// Refusing the whole write rather than the one entry is the point: a
// misconfigured list cannot be partially honoured, because what it
// *meant* to cover is exactly what cannot be determined from it.
/// Validates that all entries in the protected path list are absolute.
fn all_absolute(
  protected: List(String),
  path: String,
) -> Result(Nil, PathError) {
  case list.find(protected, fn(entry) { !string.starts_with(entry, "/") }) {
    Error(Nil) -> Ok(Nil)
    Ok(entry) -> Error(ProtectionMisconfigured(path:, protected: entry))
  }
}

// Whether one protected entry covers the resolved write target.
//
// The entry is tested in both its lexical and its real-filesystem
// forms. The lexical form is what the policy itself says and what the
// helper is handed; the resolved form is what a bwrap mask actually
// lands on, since mounting follows symlinks — and the target here is
// already resolved, so comparing it against an unresolved entry would
// miss exactly the case `resolve_real` exists for (a symlinked
// workspace root, say). Where the two agree, which is the ordinary
// case, this is one comparison twice.
//
// The comparison itself is `broker/policy.covers` — the same function
// composition judges roots with and `codemode/launch` judges jail
// reachability by, so these enforcement points cannot drift. It matches
// by path component, which is the whole point: `.gitx/file` merely
// shares a textual prefix with `.git` and is not protected by it.
//
// The entry is known absolute here: `resolve_writable` refuses a
// relative one before this is reached, which is what keeps `normalize`
// from silently rooting `.git` at `/`.
/// Checks whether an entry lexically or physically covers the target.
fn covers_target(
  filesystem: FileSystem,
  entry: String,
  resolved: String,
) -> Bool {
  let lexical = normalize(entry)
  let real = walk(filesystem, lexical) |> result.unwrap(or: lexical)
  policy.covers(root: lexical, path: resolved)
  || policy.covers(root: real, path: resolved)
}

// --- fs_read -------------------------------------------------------------

/// A read-only virtual namespace served by `fs_read`.
///
/// Constructor invariants: `name` contains no `://`; `read` receives the
/// suffix after that separator, including the empty suffix for an index.
/// The resolver returns text or a typed refusal and never treats a virtual
/// reference as a filesystem path.
pub type Scheme {
  Scheme(
    /// The prefix before `://`.
    name: String,
    /// One sentence added to the `fs_read` description.
    summary: String,
    /// Resolve the suffix for the calling strand without filesystem fallback.
    read: fn(Ctx, String) -> Result(String, SchemeRefusal),
  )
}

/// Why a registered virtual namespace could not answer a read.
pub type SchemeRefusal {
  /// The named item does not exist in this namespace.
  NotFound(
    /// The missing item, named in the resolver's vocabulary.
    what: String,
  )

  /// The backing service cannot answer this request.
  Unavailable(
    /// Why the backing service cannot answer.
    reason: String,
  )

  /// The reference has an invalid shape.
  Malformed(
    /// Why the suffix cannot be parsed.
    reason: String,
  )
}

/// The `fs_read` tool: anchored text windows or whole images.
///
/// ## Examples
///
/// ```gleam
/// assert fs.read_tool().name == "fs_read"
/// ```
///
pub fn read_tool() -> tool.Tool {
  read_tool_with([])
}

/// Build `fs_read` with host-provided read-only virtual namespaces.
///
/// Registration order determines the order of scheme descriptions in the
/// model-facing tool definition. An empty list preserves the ordinary file
/// reader's description and behavior.
///
/// ## Examples
///
/// ```gleam
/// // fs.read_tool_with([codemode.cap_scheme(mode), job.scheme(jobs)])
/// ```
///
pub fn read_tool_with(schemes: List(Scheme)) -> tool.Tool {
  tool.Tool(
    name: "fs_read",
    description: "Read a text file as anchored lines (line:anchor|text). "
      <> "Use offset/limit to window large files; `limit` without `offset` "
      <> "returns the first `limit` lines, so pass `offset` to read anywhere "
      <> "but the start of the file. Anchors are what fs_edit "
      <> "hunks must reference, and the result text carries the file digest "
      <> "fs_edit requires. PNG, JPEG, GIF, and WebP files return images for "
      <> "visual inspection; offset/limit apply only to text."
      <> scheme_sentences(schemes),
    prompt_snippet: Some(
      "`fs_read` reads a text file as anchored lines, which is where an "
      <> "edit's anchors come from, or returns an image for visual inspection. "
      <> "A path the session's readable roots do not cover requires approval "
      <> "or is refused; `code_mode` or `bash` can ask for more with "
      <> "`permissions.readable_roots`."
      <> scheme_sentences(schemes),
    ),
    schema: tool.object_schema(
      [
        #(
          "path",
          tool.string_property(
            "file path; outside session access requires approval",
          ),
        ),
        #(
          "offset",
          tool.integer_property("1-based first line of the window (default 1)"),
        ),
        #(
          "limit",
          tool.integer_property(
            "maximum lines to return (default "
            <> int.to_string(default_read_lines)
            <> ")",
          ),
        ),
      ],
      ["path"],
    ),
    replay: tool.Safe,
    execution_mode: tool.Concurrent,
    requirements: read_only_requirements,
    run: fn(ctx, args) { run_read(schemes, ctx, args) },
  )
}

fn scheme_sentences(schemes: List(Scheme)) -> String {
  schemes
  |> list.map(fn(scheme) { " " <> scheme.summary })
  |> string.concat
}

/// Parses arguments and dispatches virtual scheme or local file reads.
fn run_read(schemes: List(Scheme), ctx: Ctx, args: JsonValue) -> ToolOutcome {
  use path <- tool.with_arg(tool.required_string(args, "path"))
  use offset <- tool.with_arg(tool.optional_int(args, "offset"))
  use limit <- tool.with_arg(tool.optional_int(args, "limit"))
  let offset = option.unwrap(offset, 1)
  let limit = option.unwrap(limit, default_read_lines)
  use <- bool.lazy_guard(when: offset < 1 || limit < 1, return: fn() {
    tool.failure("invalid arguments: offset and limit must be >= 1")
  })

  // Check for virtual scheme prefix before resolving local file.
  case string.split_once(path, on: "://") {
    Ok(#(name, reference)) ->
      scheme_outcome(schemes, ctx, name, reference, offset, limit)
    Error(Nil) -> file_outcome(ctx, path, offset, limit)
  }
}

// A virtual reference is resolved before path approval and never falls back
// to the filesystem. Ordinary paths retain the existing approval boundary.
/// Reads a file from disk, returning an image block or text window outcome.
fn file_outcome(
  ctx: Ctx,
  path: String,
  offset: Int,
  limit: Int,
) -> ToolOutcome {
  use resolved <- tool.or_outcome(
    resolve_invocation(ctx, path, Reading),
    fn(outcome) { outcome },
  )
  use bytes <- tool.or_outcome(
    read_bytes(ctx.filesystem, resolved),
    read_error_outcome,
  )

  // Render image if recognizable binary header, otherwise decode UTF-8 text.
  case image_media_type(bytes) {
    Some(mime_type) -> image_outcome(path, bytes, mime_type)
    None -> {
      use content <- tool.or_outcome(
        bit_array.to_string(bytes) |> result.replace_error(NotText),
        read_error_outcome,
      )
      read_outcome(path, content, offset, limit)
    }
  }
}

/// Dispatches a virtual URI read to its registered scheme resolver.
fn scheme_outcome(
  schemes: List(Scheme),
  ctx: Ctx,
  name: String,
  reference: String,
  offset: Int,
  limit: Int,
) -> ToolOutcome {
  // Lookup matching scheme or fallback to the built-in blob scheme.
  let matched = case list.find(schemes, fn(scheme) { scheme.name == name }) {
    Ok(scheme) -> Ok(scheme)
    Error(Nil) if name == "blob" -> Ok(blob_scheme())
    Error(Nil) -> Error(Nil)
  }

  use scheme <- tool.or_outcome(matched, fn(_missing) {
    unknown_scheme_outcome(schemes, name)
  })
  use body <- tool.or_outcome(
    scheme.read(ctx, reference),
    scheme_refusal_outcome,
  )
  scheme_read_outcome(scheme.name, body, offset, limit)
}

/// Virtual `blob://<ref>` namespace for reading overflowed tool outputs and
/// emitted artifacts from the calling session's blob store.
///
/// ## Examples
///
/// ```gleam
/// assert fs.blob_scheme().name == "blob"
/// ```
///
pub fn blob_scheme() -> Scheme {
  Scheme(
    name: "blob",
    summary: "`blob://<ref>` reads an overflowed tool output or emitted artifact from this session's blob store.",
    read: read_blob_scheme,
  )
}

/// Reads a content-addressed blob payload from the session blob store.
fn read_blob_scheme(
  ctx: Ctx,
  reference: String,
) -> Result(String, SchemeRefusal) {
  use <- bool.guard(
    when: !blob.valid_ref(reference),
    return: Error(Malformed(
      reason: "blob reference must be a sha256-<hex> content address",
    )),
  )
  let resolved = blob.ref_path(normalize(ctx.blob_root), reference)

  // Read the blob file from disk and translate errors into scheme refusals.
  case read_text_file(filesystem: ctx.filesystem, resolved:) {
    Ok(content) -> Ok(content)
    Error(ReadFailed(tool.FsNotFound(..))) ->
      Error(NotFound(what: "blob `" <> reference <> "`"))
    Error(ReadFailed(tool.FsPermissionDenied(path:))) ->
      Error(Unavailable(reason: "permission denied: " <> path))
    Error(ReadFailed(tool.FsFailure(path:, reason:))) ->
      Error(Unavailable(reason: reason <> ": " <> path))
    Error(TooLarge(..)) ->
      Error(Unavailable(reason: "blob is larger than max_read_bytes"))
    Error(NotText) -> Error(Unavailable(reason: "blob is not valid UTF-8 text"))
  }
}

/// Produces a tool failure listing available schemes when an unknown scheme is requested.
fn unknown_scheme_outcome(schemes: List(Scheme), name: String) -> ToolOutcome {
  // Describe available schemes on this host.
  let served = case schemes {
    [] -> "this host serves only file paths"
    _ ->
      "this host serves "
      <> string.join(
        list.map(schemes, fn(scheme) { scheme.name <> "://" }),
        ", ",
      )
  }

  tool.failure("unknown scheme `" <> name <> "://`; " <> served)
  |> tool.with_details(
    json.Object([
      #("error", json.String("unknown_scheme")),
      #("scheme", json.String(name)),
    ]),
  )
}

/// Converts a `SchemeRefusal` into a structured tool failure outcome.
fn scheme_refusal_outcome(refusal: SchemeRefusal) -> ToolOutcome {
  // Map the refusal to a machine-readable code and explanatory message.
  let #(code, reason) = case refusal {
    NotFound(what:) -> #("scheme_not_found", "no such " <> what)
    Unavailable(reason:) -> #("scheme_unavailable", reason)
    Malformed(reason:) -> #(
      "scheme_malformed",
      "malformed reference: " <> reason,
    )
  }

  tool.failure(reason)
  |> tool.with_details(
    json.Object([
      #("error", json.String(code)),
      #("reason", json.String(reason)),
    ]),
  )
}

/// Virtual text uses the same line window and inline byte limit as files, but
/// has no digest or edit anchors because no file edit can target it. Any line
/// wider than the inline byte budget (such as compact single-line JSON from a
/// spilled `code_mode` `report.value`) is wrapped on UTF-8 codepoint boundaries
/// into `scheme_line_chunk_bytes` segments first, and `clamp_scheme_window`
/// trims multi-line windows to the lines that fit so callers page forward with
/// `offset` instead of hitting an unwindowable failure at `limit = 1`.
fn scheme_read_outcome(
  scheme: String,
  body: String,
  offset: Int,
  limit: Int,
) -> ToolOutcome {
  let budget = blob.overflow_threshold_bytes - scheme_continuation_reserve_bytes
  let normalized = wrap_overbudget_scheme_lines(body, budget)
  let window = clamp_scheme_window(hashline.window(normalized, offset:, limit:))

  // Join windowed lines or render empty indicator.
  let text = case window.lines {
    [] -> empty_window_text(window.total_lines, offset)
    lines -> string.join(list.map(lines, fn(line) { line.text }), "\n")
  }

  let text = text <> continuation(window)
  use <- bool.lazy_guard(
    when: bit_array.byte_size(<<text:utf8>>) > blob.overflow_threshold_bytes,
    return: fn() {
      tool.failure("virtual read is too large; use a smaller `limit`")
    },
  )
  tool.success(text)
  |> tool.with_details(
    json.Object([
      #("scheme", json.String(scheme)),
      #("offset", json.Int(window.offset)),
      #("limit", json.Int(limit)),
      #("total_lines", json.Int(window.total_lines)),
      #("has_more", json.Bool(window.has_more)),
    ]),
  )
}

// Headroom reserved for the trailing `(lines X-Y of Z; read the rest with offset W)`
// continuation notice when clamping a multi-line virtual read to the inline byte cap.
const scheme_continuation_reserve_bytes = 128

// Byte width of each synthetic line when splitting a single virtual line that
// exceeds the inline read budget (e.g. compact JSON spilled to `blob://`).
const scheme_line_chunk_bytes = 4096

/// Splits only lines exceeding `budget` into UTF-8-safe `scheme_line_chunk_bytes` lines.
fn wrap_overbudget_scheme_lines(body: String, budget: Int) -> String {
  // Fast path when the entire payload already fits within the inline byte budget.
  case bit_array.byte_size(<<body:utf8>>) <= budget {
    True -> body
    False -> {
      let lines = string.split(body, "\n")

      // Only split individual lines that exceed the budget so multi-line offsets stay unchanged.
      case
        list.any(lines, fn(line) { bit_array.byte_size(<<line:utf8>>) > budget })
      {
        False -> body
        True ->
          lines
          |> list.flat_map(fn(line) { split_overbudget_line(line, budget) })
          |> string.join("\n")
      }
    }
  }
}

/// Leaves lines within `budget` untouched and chunks wider lines on UTF-8 boundaries.
fn split_overbudget_line(line: String, budget: Int) -> List(String) {
  let bits = <<line:utf8>>
  let total = bit_array.byte_size(bits)

  // Keep normal lines intact and slice only over-budget lines.
  case total <= budget {
    True -> [line]
    False -> split_utf8_chunks(bits, 0, total, [])
  }
}

/// Slices `bits` into valid UTF-8 strings of at most `scheme_line_chunk_bytes` bytes.
fn split_utf8_chunks(
  bits: BitArray,
  start: Int,
  total: Int,
  acc: List(String),
) -> List(String) {
  let remaining = total - start

  // Stop once every byte of the line has been emitted.
  case remaining <= 0 {
    True -> list.reverse(acc)
    False -> {
      let target = int.min(remaining, scheme_line_chunk_bytes)
      let #(piece, consumed) = utf8_prefix_at(bits, start, target)
      split_utf8_chunks(bits, start + consumed, total, [piece, ..acc])
    }
  }
}

/// Finds the longest valid UTF-8 slice in `[max_len - 3 .. max_len]` starting at `start`.
fn utf8_prefix_at(bits: BitArray, start: Int, max_len: Int) -> #(String, Int) {
  let decoded = {
    use raw <- result.try(bit_array.slice(bits, start, max_len))
    bit_array.to_string(raw)
  }

  // Back off up to three UTF-8 continuation bytes when the cut splits a codepoint.
  case decoded {
    Ok(piece) -> #(piece, max_len)
    Error(Nil) -> utf8_prefix_at(bits, start, max_len - 1)
  }
}

/// Clamps a virtual read window's lines to fit within inline threshold bytes.
fn clamp_scheme_window(window: hashline.Window) -> hashline.Window {
  let budget = blob.overflow_threshold_bytes - scheme_continuation_reserve_bytes
  let #(kept, trimmed) = take_lines_within_bytes(window.lines, budget, 0, [])

  // Set has_more flag if lines were trimmed to fit budget.
  case trimmed {
    False -> window
    True -> hashline.Window(..window, lines: kept, has_more: True)
  }
}

/// Slices lines that fit within byte budget, indicating if any lines were trimmed.
fn take_lines_within_bytes(
  remaining: List(hashline.AnchoredLine),
  budget: Int,
  used: Int,
  acc: List(hashline.AnchoredLine),
) -> #(List(hashline.AnchoredLine), Bool) {
  // Accumulate lines until budget exhausted or remaining lines empty.
  case remaining, acc {
    [], _ -> #(list.reverse(acc), False)
    [line, ..rest], [] -> {
      let line_bytes = bit_array.byte_size(<<line.text:utf8>>)

      // Check whether the first line alone fits the byte budget.
      case line_bytes <= budget {
        True -> take_lines_within_bytes(rest, budget, line_bytes, [line])
        False -> #([line], rest != [])
      }
    }
    [line, ..rest], _ -> {
      let next_used = used + 1 + bit_array.byte_size(<<line.text:utf8>>)

      // Check whether appending this line stays within budget.
      case next_used <= budget {
        True -> take_lines_within_bytes(rest, budget, next_used, [line, ..acc])
        False -> #(list.reverse(acc), True)
      }
    }
  }
}

// File contents determine the media type; a misleading extension must not
// turn a text file into an image or hide a supported image from the model.
/// Inspects magic header bytes to recognize PNG, JPEG, GIF, or WebP images.
fn image_media_type(bytes: BitArray) -> Option(String) {
  case bytes {
    <<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, _:bits>> ->
      Some("image/png")
    <<0xFF, 0xD8, 0xFF, _:bits>> -> Some("image/jpeg")
    <<"GIF87a", _:bits>> | <<"GIF89a", _:bits>> -> Some("image/gif")
    <<"RIFF", _:size(32), "WEBP", _:bits>> -> Some("image/webp")
    _ -> None
  }
}

// Images use the existing durable tool-result block. The accompanying text
// identifies the file even when a later text-only turn placeholders its pixels.
/// Packages base64 image data into an image tool result block.
fn image_outcome(
  path: String,
  bytes: BitArray,
  mime_type: String,
) -> ToolOutcome {
  let outcome = tool.success("Image: " <> path <> " (" <> mime_type <> ")")
  tool.ToolOutcome(
    ..outcome,
    content: list.append(outcome.content, [
      ToolResultImage(bit_array.base64_encode(bytes, True), mime_type),
    ]),
  )
  |> tool.with_details(
    json.Object([
      #("path", json.String(path)),
      #("mime_type", json.String(mime_type)),
      #("byte_size", json.Int(bit_array.byte_size(bytes))),
    ]),
  )
}

/// Renders an anchored window of file text along with digest and continuation info.
fn read_outcome(
  path: String,
  content: String,
  offset: Int,
  limit: Int,
) -> ToolOutcome {
  let window = hashline.window(content, offset:, limit:)
  let digest = hashline.digest(content)

  // Render hashline anchored lines or empty window notice.
  let lines = case window.lines {
    [] -> empty_window_text(window.total_lines, offset)
    _ -> hashline.render(window)
  }

  // Provider adapters intentionally omit presentation details. The digest is
  // an edit prerequisite, so it must travel in model-visible result content
  // beside the anchors, including for an empty file or a windowed read.
  let text = "digest: " <> digest <> "\n" <> lines <> continuation(window)

  // An anchored read must stay inline — anchors in a blob would be
  // useless for planning edits — so an oversized window is refused
  // (spec §3.2 overflow applies to opaque outputs like bash/grep;
  // windowing is fs_read's bounding mechanism).
  use <- bool.lazy_guard(
    when: bit_array.byte_size(<<text:utf8>>) > blob.overflow_threshold_bytes,
    return: fn() {
      tool.failure(
        "the requested window renders larger than "
        <> int.to_string(blob.overflow_threshold_bytes)
        <> " bytes; read a smaller window (lower `limit`)",
      )
    },
  )
  tool.success(text)
  |> tool.with_details(
    json.Object([
      #("path", json.String(path)),
      #("offset", json.Int(window.offset)),
      #("limit", json.Int(limit)),
      #("total_lines", json.Int(window.total_lines)),
      #("has_more", json.Bool(window.has_more)),
      #("trailing_newline", json.Bool(window.trailing_newline)),
      #("digest", json.String(digest)),
      #("anchor_version", json.Int(hashline.anchor_version)),
    ]),
  )
}

// What the model is told when the window it received is not the whole
// file, and nothing at all when it is.
//
// `has_more`, `total_lines` and the continuing `offset` are all in
// `with_details`, and no provider adapter puts that object on the wire: a
// model reading a file longer than its window otherwise receives the
// leading lines with no statement that any others exist, which reads
// exactly like a complete file. Stating which lines of how many arrived is
// the difference between paging on and reading the same first window
// again, and the continuing offset is stated only when there is something
// after the window to continue to.
//
// A window at an offset past the end has no lines in it, and the file's
// length is already in `empty_window_text`; naming a range there would
// invert it, so the empty window says nothing here.
/// Formats a continuation notice showing lines returned and pagination hint.
fn continuation(window: hashline.Window) -> String {
  let returned = list.length(window.lines)
  let whole_file = !window.has_more && window.offset == 1
  use <- bool.guard(when: whole_file || returned == 0, return: "")
  let last = window.offset + returned - 1
  let range =
    "\n(lines "
    <> int.to_string(window.offset)
    <> "-"
    <> int.to_string(last)
    <> " of "
    <> int.to_string(window.total_lines)

  // Append next offset recommendation when more lines remain.
  case window.has_more {
    False -> range <> ")"
    True ->
      range <> "; read the rest with offset " <> int.to_string(last + 1) <> ")"
  }
}

// The message for a window with no lines in it: an empty file reads
// differently from an offset past the end of a non-empty one.
/// Returns descriptive message for empty file or offset past end of file.
fn empty_window_text(total_lines: Int, offset: Int) -> String {
  case total_lines {
    0 -> "(empty file)"
    total ->
      "(no lines at offset "
      <> int.to_string(offset)
      <> "; the file has "
      <> int.to_string(total)
      <> " lines)"
  }
}

/// Why a resolved path did not yield text. The structured half of what
/// `read_error_outcome` renders as prose.
///
/// Split out so a caller that is not a tool — the code-mode capability
/// bridge answering `cap/fs.read`, which owes a program a typed error
/// rather than a sentence — reaches the same three decisions without
/// re-deriving any of them. The tools themselves go on rendering these
/// through `read_error_outcome`, which is where the wording lives.
pub type ReadError {
  /// The `FileSystem` seam refused the read.
  ReadFailed(error: FsError)

  /// The file is larger than `max_read_bytes` (the large-file guard).
  TooLarge(size: Int, limit: Int)

  /// The file's bytes are not valid UTF-8, so there is no text to
  /// return.
  NotText
}

/// Reads a complete UTF-8 file through the native tool's read authority.
///
/// Paths are canonicalized before the exact target is authorized, as for
/// `fs_read`. The whole-file byte bound and text decoding are shared with
/// `read_text_file`; this helper returns source text without windows,
/// anchors or image interpretation. Read approval remains scoped to this
/// invocation and grants no authority to a later call.
///
/// ## Examples
///
/// ```gleam
/// // fs.read_text(ctx, "analysis.gleam") == Ok(source)
/// ```
///
pub fn read_text(ctx: Ctx, path: String) -> Result(String, ToolOutcome) {
  use path <- result.try(
    resolve_blob_uri(ctx.blob_root, path) |> result.map_error(read_path_outcome),
  )
  use resolved <- result.try(resolve_invocation(ctx, path, Reading))
  read_text_file(ctx.filesystem, resolved)
  |> result.map_error(read_error_outcome)
}

/// Reads a regular file's bytes for a caller holding the tool's `Ctx`, under the
/// same policy, approval and size bound as `fs_read`. It is for a tool that hands
/// a file on whole and never shows it, so the bytes need not be text.
///
/// ## Examples
///
/// ```gleam
/// // fs.read_whole(ctx, "report.pdf") == Ok(bytes)
/// ```
///
pub fn read_whole(ctx: Ctx, path: String) -> Result(BitArray, ToolOutcome) {
  use resolved <- result.try(resolve_invocation(ctx, path, Reading))
  read_bytes(ctx.filesystem, resolved) |> result.map_error(read_error_outcome)
}

/// Reads a resolved path as text, subject to the large-file guard.
///
/// **`resolved` must already have come out of `resolve_real`.** This
/// function performs no path discipline of its own — it takes a path
/// that has been resolved against the real filesystem and checked under
/// the workspace root, and reads it. Handing it an unresolved path
/// reintroduces exactly the symlink hole `resolve_real` closes, which is
/// why the harness-side callers all pass its output straight through.
///
/// ## Examples
///
/// ```gleam
/// // fs.read_text_file(filesystem, resolved) == Ok("hello\n")
/// ```
///
pub fn read_text_file(
  filesystem filesystem: FileSystem,
  resolved resolved: String,
) -> Result(String, ReadError) {
  use bytes <- result.try(read_bytes(filesystem, resolved))
  bit_array.to_string(bytes) |> result.replace_error(NotText)
}

// Text capability reads and multimodal tool reads share the same byte bound.
// Only fs_read interprets image bytes; cap/fs.read remains a text operation.
/// Reads the raw bytes of a regular file, rejecting directories, special files or oversized files.
fn read_bytes(
  filesystem: FileSystem,
  resolved: String,
) -> Result(BitArray, ReadError) {
  // Only a regular file is read. The bound below is checked after the read,
  // so a device or a FIFO would hang or exhaust the VM before it applied.
  use regular <- result.try(
    filesystem.is_file(resolved) |> result.map_error(ReadFailed),
  )
  use <- bool.lazy_guard(when: !regular, return: fn() {
    Error(ReadFailed(not_regular(filesystem, resolved)))
  })
  use bytes <- result.try(
    filesystem.read(resolved) |> result.map_error(ReadFailed),
  )
  let size = bit_array.byte_size(bytes)
  use <- bool.guard(
    when: size > max_read_bytes,
    return: Error(TooLarge(size:, limit: max_read_bytes)),
  )
  Ok(bytes)
}

// Why a path that is not a regular file could not be read: absent, which the
// ordinary read reports as not found, or present as a directory, device,
// FIFO or socket.
fn not_regular(filesystem: FileSystem, resolved: String) -> FsError {
  case filesystem.read_link(resolved) {
    Ok(tool.LinkMissing) -> tool.FsNotFound(path: resolved)
    _ -> tool.FsFailure(path: resolved, reason: "not a regular file")
  }
}

// The prose the text tools have always answered a failed read with, one
// sentence per `ReadError`. Extracting the decision above left the
// wording here, unchanged, so a model reads what it read before.
/// Formats a `ReadError` into a user-facing tool failure outcome.
fn read_error_outcome(error: ReadError) -> ToolOutcome {
  case error {
    ReadFailed(error:) -> fs_error_outcome(error)
    TooLarge(size: _, limit:) ->
      tool.failure(
        "file is larger than "
        <> int.to_string(limit)
        <> " bytes; read it in pieces with the bash tool instead",
      )
    NotText ->
      tool.failure(
        "file is not valid UTF-8 text; use the bash tool for binary files",
      )
  }
}

// --- fs_write ------------------------------------------------------------

/// What a host is told after `fs_write` or `fs_edit` lands a write: the
/// resolved path just written, answered with an optional block of text to
/// append to the call's result.
///
/// It exists for post-edit diagnostics (ADR-015 §6): the language server
/// that owns the file is told of the change and its settled diagnostics
/// join the result, so a model learns it broke the build in the same turn
/// it broke it. It is a closure rather than a value this package computes
/// because this module must not reach a language server — the client owns
/// the session's server and fills this seam from the session's language-server
/// door exactly as it fills `Agency` or `CodeMode`. `None` is the answer
/// for a path no server owns, and it leaves the result exactly as it was.
///
/// The observer runs only after the bytes are on disk, never on a failed
/// or refused write: a server told of a change that did not happen would
/// report diagnostics for text that is not there.
pub type WriteObserver =
  fn(String) -> Option(String)

// The observer a host with no language servers has: every write goes
// unremarked, and the result is the one these tools have always rendered.
fn unobserved(_resolved: String) -> Option(String) {
  None
}

// Appends an observer's block to a result's text and its details.
//
// The block goes after everything the result already says, behind a blank
// line. Order is the contract: an edit's first two lines — the hunk count,
// then `digest:` — are what the model and the terminal read off it, and a
// block in front of them would move the digest the next edit is planned
// with.
fn observed_text(text: String, observed: Option(String)) -> String {
  case observed {
    None -> text
    Some(block) -> text <> "\n\n" <> block
  }
}

// The same block, whole, in the structured half under `diagnostics`, so a
// client can show it apart from the text it trails.
/// Appends observed diagnostics text into details fields if present.
fn observed_fields(
  fields: List(#(String, JsonValue)),
  observed: Option(String),
) -> List(#(String, JsonValue)) {
  case observed {
    None -> fields
    Some(block) -> list.append(fields, [#("diagnostics", json.String(block))])
  }
}

/// The `fs_write` tool: create or replace a whole file.
///
/// ## Examples
///
/// ```gleam
/// assert fs.write_tool().name == "fs_write"
/// ```
///
pub fn write_tool() -> tool.Tool {
  write_tool_with(unobserved)
}

/// Build `fs_write` with a host's `WriteObserver`, whose block is appended
/// to every successful write's result. `write_tool()` is this with an
/// observer that always answers `None`.
///
/// ## Examples
///
/// ```gleam
/// // fs.write_tool_with(fn(resolved) { diagnostics_after(resolved) })
/// ```
///
pub fn write_tool_with(observer: WriteObserver) -> tool.Tool {
  tool.Tool(
    name: "fs_write",
    description: "Create or overwrite a whole file with the given content. "
      <> "Parent directories are created as needed. A successful write "
      <> "returns the file's digest and the anchors of what it wrote, so a "
      <> "following fs_edit of the file needs no fs_read.",
    prompt_snippet: Some(
      "`fs_write` creates or replaces a whole file, and returns its digest "
      <> "and anchors so a following edit needs no read.",
    ),
    schema: tool.object_schema(
      [
        #(
          "path",
          tool.string_property(
            "file path; outside session access requires approval",
          ),
        ),
        #("content", tool.string_property("the complete new file content")),
      ],
      ["path", "content"],
    ),
    replay: tool.Safe,
    execution_mode: tool.Exclusive,
    requirements: workspace_requirements,
    run: fn(ctx, args) { run_write(observer, ctx, args) },
  )
}

/// Executes an `fs_write` invocation by resolving, checking policy, and writing whole bytes.
fn run_write(
  observer: WriteObserver,
  ctx: Ctx,
  args: JsonValue,
) -> ToolOutcome {
  use path <- tool.with_arg(tool.required_string(args, "path"))
  use content <- tool.with_arg(tool.required_string(args, "content"))
  use resolved <- tool.or_outcome(
    resolve_invocation(ctx, path, Writing),
    fn(outcome) { outcome },
  )
  let bytes = <<content:utf8>>
  use Nil <- tool.or_outcome(
    write_whole(filesystem: ctx.filesystem, resolved:, bytes:),
    fs_error_outcome,
  )

  // The bytes are on disk; only now may anything be told they changed.
  write_outcome(path, content, bytes, observer(resolved))
}

/// Creates any missing parent directories, then writes the whole file —
/// the two-step seam operation a whole-file write needs from a resolved
/// path.
///
/// **`resolved` must already have come out of `resolve_for_write` or
/// `resolve_writable`.** This performs no path discipline and no
/// protected-path check of its own; it is the write half only.
///
/// Public for the reason `resolve_writable` is: the capability bridge's
/// `fs.write` closure serves the same contract as `fs_write` and must
/// create parents the same way. Two doors onto one workspace that
/// disagree about whether `new_dir/file.txt` needs an existing `new_dir`
/// is a difference a program discovers by failing.
///
/// ## Examples
///
/// ```gleam
/// // fs.write_whole(filesystem:, resolved: "/work/a/b.txt", bytes: <<>>)
/// ```
///
pub fn write_whole(
  filesystem filesystem: FileSystem,
  resolved resolved: String,
  bytes bytes: BitArray,
) -> Result(Nil, FsError) {
  use Nil <- result.try(
    filesystem.create_directory_all(parent_directory(resolved)),
  )
  filesystem.write(resolved, bytes)
}

// A write's result carries what the next edit of the file needs.
//
// The first line is unchanged. After it comes the digest, always, because
// it is one short line and `fs_edit` cannot be planned without it; then the
// whole file's anchors under the same heading, through the same renderer
// and the same cap as an edit's. Before this, a write followed by an edit
// of the file just written always cost an `fs_read` in between, even though
// the harness had the exact content in hand at the moment it wrote it.
//
// `fs_write`'s `content` is a required *string*, so a write is always text
// and there is no binary or image payload for anchors to be wrong about.
/// Builds success tool outcome for a write, including byte count, digest, and fresh anchors.
fn write_outcome(
  path: String,
  content: String,
  bytes: BitArray,
  observed: Option(String),
) -> ToolOutcome {
  let size = bit_array.byte_size(bytes)
  let text =
    "wrote "
    <> int.to_string(size)
    <> " bytes to "
    <> path
    <> "\ndigest: "
    <> hashline.digest(content)
    <> written_anchor_text(content, size)
  tool.success(observed_text(text, observed))
  |> tool.with_details(
    json.Object(observed_fields(
      [#("path", json.String(path)), #("bytes", json.Int(size))],
      observed,
    )),
  )
}

/// Computes fresh anchor text for the written file or returns an oversized warning.
///
/// The whole written file as one region, or the standing-in line when it is
/// too large.
///
/// The size check comes first and decides on its own wherever it can:
/// anchored rendering is strictly larger than the content it renders, since
/// every line gains its number, its anchor and two delimiters, so a file
/// already at the cap cannot fit inside the block and there is no reason to
/// annotate it to find that out. Under the cap, the ordinary path runs and
/// the early-stop fold still has the final say — a file of very many very
/// short lines pays more in anchors than in content.
fn written_anchor_text(content: String, size: Int) -> String {
  use <- bool.lazy_guard(when: size >= max_fresh_anchor_bytes, return: fn() {
    oversized_text(write_too_large(hashline.Region(start: 1, end: 1)))
  })
  let annotated = hashline.annotate(content)
  let total_lines = list.length(annotated)

  // An empty file yields `Region(1, 0)`, which `fresh_anchor_text` never
  // renders: it answers the empty-file notice from `total_lines` first.
  fresh_anchor_text(
    [hashline.Region(start: 1, end: total_lines)],
    annotated,
    total_lines,
    oversized: write_too_large,
  )
}

// The directory part of an absolute path ("/" for top-level entries).
/// Returns the directory containing path, or root if top-level.
fn parent_directory(path: String) -> String {
  case path_segments.split(path) |> list.reverse {
    [_name, ..rest] ->
      case list.reverse(rest) |> string.join(with: "/") {
        "" -> "/"
        parent -> parent
      }
    [] -> "/"
  }
}

// --- fs_edit -------------------------------------------------------------

/// The `fs_edit` tool: anchor-checked multi-hunk edits.
///
/// ## Examples
///
/// ```gleam
/// assert fs.edit_tool().name == "fs_edit"
/// ```
///
pub fn edit_tool() -> tool.Tool {
  edit_tool_with(unobserved)
}

/// Build `fs_edit` with a host's `WriteObserver`, whose block is appended
/// after everything a successful edit's result renders — after the fresh
/// anchors, and never ahead of the fixed first two lines. `edit_tool()` is
/// this with an observer that always answers `None`.
///
/// ## Examples
///
/// ```gleam
/// // fs.edit_tool_with(fn(resolved) { diagnostics_after(resolved) })
/// ```
///
pub fn edit_tool_with(observer: WriteObserver) -> tool.Tool {
  tool.Tool(
    name: "fs_edit",
    description: "Apply anchored edit hunks to a file. When you do not have "
      <> "current anchors, call fs_read first. Pass the digest from "
      <> "fs_read's result text; each hunk references lines by the {line, anchor} "
      <> "pairs from fs_read. A stale anchor or a changed file rejects the "
      <> "whole edit and returns fresh anchors and the fresh digest. A "
      <> "successful edit returns the fresh digest and the fresh anchors of "
      <> "the regions it changed, so a following edit of the same region "
      <> "needs no fs_read. A hunk's `lines` are file text: never copy "
      <> "fs_read's `N:anchor|` prefix into them, and an edit that does is "
      <> "refused. Provide one or more hunks; an empty array is invalid.",
    prompt_snippet: Some(
      "`fs_edit` applies anchored hunks to a file, and rejects the patch "
      <> "rather than corrupting a file that moved under you. When you lack "
      <> "current anchors, call `fs_read` first; use its digest and anchors "
      <> "in one or more hunks. A successful "
      <> "edit returns the fresh digest and the changed regions' anchors, so "
      <> "chained edits of one file need one read.",
    ),
    schema: edit_schema(),
    replay: tool.Safe,
    execution_mode: tool.Exclusive,
    requirements: workspace_requirements,
    run: fn(ctx, args) { run_edit(observer, ctx, args) },
  )
}

// The `op` enum schema, naming the four hunk operations `fs_edit` accepts.
/// Returns JSON schema for the hunk op enum.
fn hunk_op_schema() -> JsonValue {
  json.Object([
    #("type", json.String("string")),
    #(
      "enum",
      json.Array([
        json.String("replace"),
        json.String("delete"),
        json.String("insert_after"),
        json.String("insert_at_start"),
      ]),
    ),
  ])
}

// The `hunks` array schema: at least one per-hunk item, checked with the
// digest before any hunk is applied.
/// Returns JSON schema for the hunks array parameter.
fn hunks_schema(hunk: JsonValue) -> JsonValue {
  json.Object([
    #("type", json.String("array")),
    #("minItems", json.Int(1)),
    #("items", hunk),
    #(
      "description",
      json.String(
        "one or more edit hunks; all anchors and the digest are checked before "
        <> "any hunk is applied",
      ),
    ),
  ])
}

/// Returns the full JSON schema for `fs_edit` arguments.
fn edit_schema() -> JsonValue {
  let anchor_ref =
    tool.object_schema(
      [
        #("line", tool.integer_property("1-based line number from fs_read")),
        #("anchor", tool.string_property("the line's anchor from fs_read")),
      ],
      ["line", "anchor"],
    )
  let hunk =
    json.Object([
      #("type", json.String("object")),
      #(
        "properties",
        json.Object([
          #("op", hunk_op_schema()),
          #("from", anchor_ref),
          #("to", anchor_ref),
          #("at", anchor_ref),
          #(
            "lines",
            tool.string_array_property(
              "the literal text of each new line, exactly as it should appear "
              <> "in the file, with its indentation and comment markers; no "
              <> "newlines, and never the `N:anchor|` prefix or anchor hashes "
              <> "that fs_read displays",
            ),
          ),
        ]),
      ),
      #("required", json.Array([json.String("op")])),
    ])
  json.Object([
    #("type", json.String("object")),
    #(
      "properties",
      json.Object([
        #(
          "path",
          tool.string_property(
            "file path; outside session access requires approval",
          ),
        ),
        #(
          "digest",
          tool.string_property(
            "the file digest from fs_read's result text; the edit applies only "
            <> "if the file is still exactly that content",
          ),
        ),
        #("hunks", hunks_schema(hunk)),
      ]),
    ),
    #(
      "required",
      json.Array([
        json.String("path"),
        json.String("digest"),
        json.String("hunks"),
      ]),
    ),
    #("additionalProperties", json.Bool(False)),
  ])
}

/// Executes an `fs_edit` invocation, applying hunks and notifying write observer.
fn run_edit(observer: WriteObserver, ctx: Ctx, args: JsonValue) -> ToolOutcome {
  use path <- tool.with_arg(tool.required_string(args, "path"))
  use digest <- tool.with_arg(tool.required_string(args, "digest"))
  use hunks <- tool.with_arg(decode_hunks(args))
  use Nil <- tool.with_arg(refuse_display_prefixes(hunks))
  use target <- tool.or_outcome(edit_target(ctx, path), fn(outcome) { outcome })
  use landed <- tool.or_outcome(
    land_plan(
      filesystem: ctx.filesystem,
      target:,
      plan: hashline.Plan(digest:, hunks:),
    ),
    land_error_outcome,
  )

  // The edit is on disk; only now may anything be told the file changed.
  let observed = observer(target.resolved)
  edit_outcome(path, landed.before, hunks, landed.edited, observed)
}

// --- the one landing path ------------------------------------------------

/// A path that has been through the write boundary: resolved against the
/// real filesystem, contained, and checked against the protected list.
///
/// Opaque so that `land_plan` cannot be handed a path that skipped any of
/// that. `read_text_file` and `write_whole` document the same precondition
/// in prose; here the type carries it, because the landing path has
/// callers outside this module — the rename lander and code mode — and a
/// caller that forgot the resolve would reopen the symlink hole
/// `resolve_real` closes and the `.git/hooks` hole `protected` closes.
/// The only ways to hold one are `edit_target` and `write_target`.
pub opaque type WriteTarget {
  WriteTarget(resolved: String)
}

/// The resolved, real path a `WriteTarget` names.
///
/// ## Examples
///
/// ```gleam
/// // fs.target_path(target) == "/work/src/main.gleam"
/// ```
///
pub fn target_path(target: WriteTarget) -> String {
  target.resolved
}

/// Resolves a write target exactly as `fs_edit` does, for a caller holding
/// the tool's `Ctx`: the same `Writing` resolution, the same protected-path
/// refusal (#105), and the same action-bound approval for a target outside
/// session access. The refusal is the in-band outcome `fs_edit` answers,
/// wording and details included.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(target) = fs.edit_target(ctx, "src/main.gleam")
/// ```
///
pub fn edit_target(ctx: Ctx, path: String) -> Result(WriteTarget, ToolOutcome) {
  resolve_invocation(ctx, path, Writing) |> result.map(WriteTarget)
}

/// Resolves a write target for a caller holding write authority but no
/// `Ctx` — a code-mode capability closure, or a language-server door — by
/// `resolve_writable_roots`, the one function behind every such door.
///
/// ## Examples
///
/// ```gleam
/// // fs.write_target(filesystem, "/work", [], ["/work/.git"], "a.txt")
/// ```
///
pub fn write_target(
  filesystem filesystem: FileSystem,
  workspace workspace: String,
  roots roots: List(String),
  protected protected: List(String),
  path path: String,
) -> Result(WriteTarget, PathError) {
  resolve_writable_roots(filesystem, workspace, roots, protected, path)
  |> result.map(WriteTarget)
}

/// What a landed plan did: the text that was on disk, and the text that
/// replaced it.
pub type Landed {
  Landed(
    /// The file's content when the plan was checked against it — the
    /// pre-image, which is the side a plan's references name.
    before: String,
    /// The content written.
    edited: String,
  )
}

/// Why a plan did not land. Nothing was written in any of these.
pub type LandError {
  /// The file could not be read as text: the seam refused, it is too
  /// large, or it is not UTF-8.
  LandUnreadable(error: ReadError)

  /// `hashline.apply` rejected the plan against the file's current
  /// content, which is carried so a rejection can render fresh anchors.
  /// `StaleContent` here is what a concurrent modification looks like.
  LandRejected(error: hashline.ApplyError, current: String)

  /// The plan applied, but the write itself failed.
  LandUnwritten(error: FsError)
}

/// Reads the target, applies the plan to exactly what is on disk, and
/// writes the result: the whole of `fs_edit` after its arguments are
/// decoded and its path resolved.
///
/// One landing path, so there is one thing to be right. `fs_edit` calls
/// it, and so does anything else that turns an answer into bytes on disk
/// — a language server's rename arrives as whole texts, which
/// `hashline.plan_between` turns into a plan bound to the text the server
/// saw. Because the plan's digest is checked against what is read here, an
/// answer computed against text that has since changed rejects as stale,
/// exactly as a stale `fs_edit` does, instead of overwriting the change.
///
/// The read-apply-write is not atomic against a writer outside this
/// process; the window is the one `fs_edit` has always had, and the
/// digest makes a replay reject rather than double-apply.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(plan) = hashline.plan_between(base:, edited:)
/// // fs.land_plan(filesystem:, target:, plan:)
/// ```
///
pub fn land_plan(
  filesystem filesystem: FileSystem,
  target target: WriteTarget,
  plan plan: hashline.Plan,
) -> Result(Landed, LandError) {
  use before <- result.try(
    read_text_file(filesystem:, resolved: target.resolved)
    |> result.map_error(LandUnreadable),
  )
  use edited <- result.try(
    hashline.apply(before, plan)
    |> result.map_error(LandRejected(error: _, current: before)),
  )
  use Nil <- result.try(
    filesystem.write(target.resolved, <<edited:utf8>>)
    |> result.map_error(LandUnwritten),
  )
  Ok(Landed(before:, edited:))
}

/// Renders a `LandError` as the in-band failure `fs_edit` answers with, so
/// a plan landed by another door is refused in the same words and the same
/// details — `stale_content` with its fresh digest and anchors included.
///
/// ## Examples
///
/// ```gleam
/// // fs.land_error_outcome(fs.LandUnwritten(error)).is_error == True
/// ```
///
pub fn land_error_outcome(error: LandError) -> ToolOutcome {
  case error {
    LandUnreadable(error:) -> read_error_outcome(error)
    LandRejected(error:, current:) -> apply_error_outcome(error, current)
    LandUnwritten(error:) -> fs_error_outcome(error)
  }
}

/// The most the fresh-anchor block appended to a successful edit may
/// occupy.
///
/// Eight kibibytes is roughly two thousand tokens, and it is the point
/// where echoing the changed regions stops being cheaper than the
/// windowed read it saves: past it the model is better served by the
/// offset and a read of its own. A handful of hunks at three lines of
/// context is a few hundred bytes, so the cap binds only on a rewrite
/// that replaced most of a file — and it keeps the whole result an order
/// of magnitude under `blob.overflow_threshold_bytes`, which the result
/// must never reach.
pub const max_fresh_anchor_bytes = 8192

// The details carry the edit as a unified diff against the pre-image, so
// a client can show what changed rather than how many hunks it took.
//
// The model's own result text opens with the same two lines it always
// has — the hunk count and the new digest, in that order, which is what
// the model and the terminal both already read off it — and then carries
// the fresh anchors of the regions the edit changed. Without them a
// success is a dead end for anchored editing: every applied hunk shifts
// the anchors around it, so the next edit of the same region has no
// current `{line, anchor}` pair to reference and the only way to get one
// is to read the file again. Echoing them is what makes a chain of edits
// on one file cost one read instead of one read per edit.
/// Constructs success tool outcome for applied edit hunks with fresh anchors.
fn edit_outcome(
  path: String,
  before: String,
  hunks: List(hashline.Hunk),
  edited: String,
  observed: Option(String),
) -> ToolOutcome {
  // One annotation of the written content serves the line count, the
  // regions' rendering, and nothing else re-walks the file.
  let annotated = hashline.annotate(edited)
  let total_lines = list.length(annotated)
  let digest = hashline.digest(edited)
  let regions = hashline.applied_regions(hunks:, edited:)
  let text =
    "applied "
    <> int.to_string(list.length(hunks))
    <> " hunk(s) to "
    <> path
    <> "\ndigest: "
    <> digest
    <> fresh_anchor_text(
      regions,
      annotated,
      total_lines,
      oversized: edit_too_large,
    )
  tool.success(observed_text(text, observed))
  |> tool.with_details(
    json.Object(observed_fields(
      [
        #("path", json.String(path)),
        #("hunks_applied", json.Int(list.length(hunks))),
        #("total_lines", json.Int(total_lines)),
        #("digest", json.String(digest)),
        #("anchor_version", json.Int(hashline.anchor_version)),
        #("diff", json.String(hashline.render_diff(before, hunks))),
      ],
      observed,
    )),
  )
}

// The literal heading the fresh-anchor block opens with. The rejection
// path spells it too, so `tools` has one spelling of it.
const fresh_anchors_heading = "Fresh anchors:"

// The changed regions rendered as anchored lines, or the one line that
// stands in for them when they are too large to be worth echoing.
//
// `Fresh anchors:` is the heading a rejection already uses for the same
// kind of payload, so a success and a failure read the same way and a
// caller learns one shape rather than two. The lines are sliced out of the
// file's own anchored lines and joined by `hashline.render_lines`, the
// renderer `fs_read` renders a window with, so the block is
// interchangeable with a windowed read of the same range and there is no
// second renderer to drift.
// `oversized` builds the one line that stands in for the block, given the
// first region: an edit names the offset its own regions begin at, a write
// has the whole file and so names the choice instead. It is a function
// because it is the branch not taken on nearly every call.
/// Renders fresh anchor text for modified regions or empty/oversized fallback.
fn fresh_anchor_text(
  regions: List(hashline.Region),
  annotated: List(hashline.AnchoredLine),
  total_lines: Int,
  oversized oversized: fn(hashline.Region) -> String,
) -> String {
  let heading = "\n" <> fresh_anchors_heading <> "\n"

  // Check whether file became empty or format changed regions.
  case regions, total_lines {
    // A file with no lines has nothing to anchor. Saying so is the useful
    // answer: the next write to it cannot reference a line, and
    // `InsertAtStart` needs no anchor.
    _, 0 -> "\n(the file is now empty)"
    [], _ -> ""
    [first, ..], _ -> {
      // Render regions within byte budget or fallback to oversized text.
      case rendered_regions(regions, annotated, string.byte_size(heading), []) {
        Ok(blocks) -> heading <> string.join(blocks, with: "\n")
        Error(Nil) -> oversized_text(oversized(first))
      }
    }
  }
}

// The heading and the standing-in sentence, so both callers and the
// size-only shortcut in `write_outcome` spell the fallback one way.
fn oversized_text(sentence: String) -> String {
  "\n" <> fresh_anchors_heading <> sentence
}

// What an edit says when its regions will not fit: the offset its own
// first region starts at, which is the read that would return them.
fn edit_too_large(first: hashline.Region) -> String {
  " the changed regions are too large to echo; read them with fs_read offset "
  <> int.to_string(first.start)
}

// What a write says when the file will not fit. Naming offset 1 would be
// useless advice — the whole file is the changed region, and reading it
// from the top is the read that did not fit — so this names the choice the
// caller has to make instead.
fn write_too_large(_first: hashline.Region) -> String {
  " the file is too large to echo; read the region you intend to edit with "
  <> "fs_read, passing offset and limit"
}

// The regions rendered in order, or `Error(Nil)` at the first one that
// takes the running size past the cap.
//
// Stopping at the cap rather than after it is what keeps a large rewrite
// cheap. Rendering every region and then measuring the whole block meant an
// edit with two hundred hunks rendered two hundred regions in order to
// throw all of them away — and when each region was built by windowing the
// file afresh, that was a re-split and a re-annotate of the whole file per
// region. Both costs are gone: the caller annotates once and this slices,
// and the walk ends as soon as the answer is known to be the offset.
/// Renders anchored lines for each region, halting if byte threshold exceeded.
fn rendered_regions(
  regions: List(hashline.Region),
  annotated: List(hashline.AnchoredLine),
  size: Int,
  built: List(String),
) -> Result(List(String), Nil) {
  // Render each region successively or stop if budget exceeded.
  case regions {
    [] -> Ok(list.reverse(built))
    [region, ..rest] -> {
      let text =
        annotated
        |> list.drop(region.start - 1)
        |> list.take(region.end - region.start + 1)
        |> hashline.render_lines

      // The joining newline counts against the cap too, so the size here
      // is the size of the block this region would end up inside.
      let size = size + string.byte_size(text) + 1
      use <- bool.guard(when: size > max_fresh_anchor_bytes, return: Error(Nil))
      rendered_regions(rest, annotated, size, [text, ..built])
    }
  }
}

/// Decodes the `hunks` array from tool arguments into a list of `hashline.Hunk`s.
fn decode_hunks(args: JsonValue) -> Result(List(hashline.Hunk), String) {
  case object_field(args, "hunks") {
    Ok(json.Array(items)) ->
      case items {
        [] -> Error("`hunks` must not be empty")
        _ -> list.try_map(items, decode_hunk)
      }
    Ok(_) -> Error("`hunks` must be an array")
    Error(Nil) -> Error("`hunks` is required")
  }
}

// Refuses an edit whose replacement text carries `fs_read`'s display prefix.
//
// Observed incident: a model pasted rendered lines (`154:af63f04c|text`)
// into `lines` as file content, the edit applied verbatim, and the file no
// longer parsed. A replacement line is the literal text of a file line, and
// no file the model means to write starts with the exact `N:xxxxxxxx|`
// shape, so the unambiguous case is refused before the file is touched. It
// runs on the decoded hunks, ahead of path resolution and the digest check,
// so a refused edit costs no read and applies nothing. `fs_write` takes one
// `content` string rather than a list of lines, and a whole-file string is
// not a paste of display lines, so it is left alone.
/// Rejects hunks whose replacement text includes verbatim `fs_read` display prefixes.
fn refuse_display_prefixes(hunks: List(hashline.Hunk)) -> Result(Nil, String) {
  hunks
  |> list.index_map(fn(hunk, index) { #(index + 1, hunk_replacement(hunk)) })
  |> list.try_each(fn(numbered) {
    let #(hunk_number, lines) = numbered
    lines
    |> list.index_map(fn(line, index) { #(index + 1, line) })
    |> list.try_each(fn(entry) {
      case hashline.display_prefix(entry.1) {
        Error(Nil) -> Ok(Nil)
        Ok(prefix) ->
          Error(
            "hunk "
            <> int.to_string(hunk_number)
            <> " line "
            <> int.to_string(entry.0)
            <> " starts with fs_read's display prefix (`"
            <> prefix
            <> "`); pass only the line's text, with no line number or anchor",
          )
      }
    })
  })
}

// The replacement text a hunk carries; a delete carries none.
/// Extracts replacement lines carried by a hunk.
fn hunk_replacement(hunk: hashline.Hunk) -> List(String) {
  case hunk {
    hashline.Replace(from: _, to: _, lines:) -> lines
    hashline.InsertAfter(at: _, lines:) -> lines
    hashline.InsertAtStart(lines:) -> lines
    hashline.Delete(from: _, to: _) -> []
  }
}

/// Decodes a single edit hunk JSON object into a `hashline.Hunk`.
fn decode_hunk(value: JsonValue) -> Result(hashline.Hunk, String) {
  use op <- result.try(tool.required_string(value, "op"))

  // Decode fields according to hunk operation kind.
  case op {
    "replace" -> {
      use from <- result.try(decode_ref(value, "from"))
      use to <- result.try(decode_ref(value, "to"))
      use lines <- result.try(required_lines(value))
      Ok(hashline.Replace(from:, to:, lines:))
    }
    "delete" -> {
      use from <- result.try(decode_ref(value, "from"))
      use to <- result.try(decode_ref(value, "to"))
      Ok(hashline.Delete(from:, to:))
    }
    "insert_after" -> {
      use at <- result.try(decode_ref(value, "at"))
      use lines <- result.try(required_lines(value))
      Ok(hashline.InsertAfter(at:, lines:))
    }
    "insert_at_start" -> {
      use lines <- result.try(required_lines(value))
      Ok(hashline.InsertAtStart(lines:))
    }
    other ->
      Error(
        "unknown hunk op `"
        <> other
        <> "` (expected replace, delete, insert_after, or insert_at_start)",
      )
  }
}

/// Decodes a line reference with line number and anchor hash.
fn decode_ref(value: JsonValue, key: String) -> Result(hashline.Ref, String) {
  // Validate presence and shape of line reference object.
  case object_field(value, key) {
    Error(Nil) -> Error("`" <> key <> "` is required for this hunk op")
    Ok(ref_value) -> {
      use line <- result.try(
        require(tool.optional_int(ref_value, "line"), when_absent: fn() {
          "`" <> key <> ".line` is required"
        }),
      )
      use anchor <- result.try(tool.required_string(ref_value, "anchor"))
      Ok(hashline.Ref(line:, anchor:))
    }
  }
}

fn required_lines(value: JsonValue) -> Result(List(String), String) {
  require(tool.optional_string_list(value, "lines"), when_absent: fn() {
    "`lines` is required for this hunk op"
  })
}

// Turns "optional, and possibly malformed" into "required, for this
// hunk op" — the shape every `tool.optional_*` decoder returns, and
// the one `decode_ref`'s line field and `required_lines` both need.
//
// `when_absent` is a thunk, not a bare `String`: `decode_ref` calls this
// once per hunk-ref of every `fs_edit`, and an eager `String` would build
// its message on every one of those calls whether the field turned out to
// be absent or not (issue #56, the same hazard R1's `bool.guard`/
// `result.unwrap` table already knows by name). Called only from the one
// branch that needs it.
/// Unwraps an optional value or returns error from lazy generator.
fn require(
  optional: Result(Option(a), String),
  when_absent when_absent: fn() -> String,
) -> Result(a, String) {
  case optional {
    Ok(Some(value)) -> Ok(value)
    Ok(None) -> Error(when_absent())
    Error(reason) -> Error(reason)
  }
}

/// Translates a `hashline.ApplyError` into an explanatory failure outcome with fresh anchors.
fn apply_error_outcome(
  error: hashline.ApplyError,
  content: String,
) -> ToolOutcome {
  // Describe the specific hunk failure cause.
  case error {
    hashline.MalformedPlan(reason:) ->
      tool.failure("invalid edit plan: " <> reason)
    hashline.OverlappingHunks(line:) ->
      tool.failure(
        "invalid edit plan: hunks overlap at line " <> int.to_string(line),
      )
    hashline.StaleAnchors(stale:) -> {
      let digest = hashline.digest(content)
      let regions =
        stale
        |> list.map(stale_region_text)
        |> string.join(with: "\n")
      tool.failure(
        "stale anchors: the file changed since it was read; re-plan against "
        <> "these fresh anchors.\ndigest: "
        <> digest
        <> "\n"
        <> regions,
      )
      |> tool.with_details(
        json.Object([
          #("error", json.String("stale_anchors")),
          #("digest", json.String(digest)),
          #("stale", json.Array(list.map(stale, encode_stale_entry))),
          #("anchor_version", json.Int(hashline.anchor_version)),
        ]),
      )
    }
    hashline.StaleContent(digest:, fresh:) ->
      tool.failure(
        "stale content: the file is no longer the exact content this edit "
        <> "was planned against (or the edit already applied); re-plan "
        <> "against the fresh file.\ndigest: "
        <> digest
        <> "\n"
        <> fresh_anchors_heading
        <> "\n"
        <> fresh_lines_text(fresh),
      )
      |> tool.with_details(
        json.Object([
          #("error", json.String("stale_content")),
          #("digest", json.String(digest)),
          #("fresh", json.Array(list.map(fresh, encode_anchored_line))),
          #("anchor_version", json.Int(hashline.anchor_version)),
        ]),
      )
  }
}

// The rendered text of one stale hunk's fresh replacement lines,
// shared by the `StaleAnchors` and `StaleContent` repair messages.
fn fresh_lines_text(fresh: List(hashline.AnchoredLine)) -> String {
  fresh
  |> list.map(hashline.render_line)
  |> string.join(with: "\n")
}

// The repair message for one stale hunk: where it was expected, and
// the fresh anchors to re-plan against.
/// Formats a stale anchor error report line.
fn stale_region_text(entry: hashline.Stale) -> String {
  "line "
  <> int.to_string(entry.line)
  <> " (expected "
  <> entry.expected
  <> "):\n"
  <> fresh_lines_text(entry.fresh)
}

/// Encodes an anchored line record to JSON.
fn encode_anchored_line(anchored: hashline.AnchoredLine) -> JsonValue {
  json.Object([
    #("line", json.Int(anchored.line)),
    #("anchor", json.String(anchored.anchor)),
    #("text", json.String(anchored.text)),
  ])
}

/// Encodes a stale entry record with expected anchor and fresh lines to JSON.
fn encode_stale_entry(entry: hashline.Stale) -> JsonValue {
  json.Object([
    #("line", json.Int(entry.line)),
    #("expected_anchor", json.String(entry.expected)),
    #("fresh", json.Array(list.map(entry.fresh, encode_anchored_line))),
  ])
}

// --- shared plumbing -----------------------------------------------------

// First occurrence of a field in a JSON object.
/// Looks up the first matching property in a JSON object.
fn object_field(value: JsonValue, key: String) -> Result(JsonValue, Nil) {
  case value {
    json.Object(fields:) ->
      list.find_map(fields, fn(entry) {
        case entry.0 == key {
          True -> Ok(entry.1)
          False -> Error(Nil)
        }
      })
    _ -> Error(Nil)
  }
}

/// Renders a `PathError` as the in-band failure result the model reads.
/// Shared with `tools/grep`, whose lexical `resolve_path` fails the same
/// way for the same reasons. A path that was being read goes through
/// `read_path_outcome` instead, which words the refusals a read can meet.
///
/// A `ProtectedPath` refusal opens with `permission denied:`, the same
/// wording `FsPermissionDenied` carries, so anything mapping these
/// outcomes onto a capability code lands on the policy-denial one; it
/// then names the entry that matched, and repeats both facts in
/// `details` under `error: "protected_path"` so a caller need not parse
/// prose.
pub fn path_outcome(error: PathError) -> ToolOutcome {
  case error {
    EmptyPath -> tool.failure("invalid arguments: `path` must not be empty")
    EscapesWorkspace(path:) ->
      tool.failure("path `" <> path <> "` resolves outside the workspace root")
    Unresolvable(path:, reason:) ->
      tool.failure("path `" <> path <> "` could not be resolved: " <> reason)
    ProtectedPath(path:, protected:) ->
      tool.failure(
        "permission denied: `"
        <> path
        <> "` resolves at or under the protected path `"
        <> protected
        <> "`, which is never writable — no approval or grant widens it",
      )
      |> tool.with_details(
        json.Object([
          #("error", json.String("protected_path")),
          #("path", json.String(path)),
          #("protected", json.String(protected)),
        ]),
      )
    JailReplaced(path:, root:) -> jail_replaced_outcome(path, root)
    ProtectionMisconfigured(path:, protected:) ->
      tool.failure(
        "permission denied: `"
        <> path
        <> "` was not written because this session's protected-path list "
        <> "is misconfigured — the entry `"
        <> protected
        <> "` is not absolute, so nothing can be judged against it. Ask "
        <> "the operator to fix the session's base policy; no approval or "
        <> "grant widens this.",
      )
      |> tool.with_details(
        json.Object([
          #("error", json.String("protection_misconfigured")),
          #("path", json.String(path)),
          #("protected", json.String(protected)),
        ]),
      )
  }
}

/// `path_outcome` for a path that was being **read**.
///
/// The two differ where the advice differs. A read outside the readable
/// roots can be opened by an approval or an operator's `/add-dir`, so the
/// refusal says how (`outside_readable_text`). A read of a protected path
/// cannot be opened by anything, and says so. Every other refusal reads the
/// same as it does for a write.
///
/// `details` carries `error: "outside_readable_roots"` or `"protected_path"`
/// so a caller need not parse the prose.
///
/// ## Examples
///
/// ```gleam
/// // fs.read_path_outcome(fs.EscapesWorkspace("../loop/README.md"))
/// ```
pub fn read_path_outcome(error: PathError) -> ToolOutcome {
  case error {
    EscapesWorkspace(path:) ->
      tool.failure(outside_readable_text(path))
      |> tool.with_details(
        json.Object([
          #("error", json.String("outside_readable_roots")),
          #("path", json.String(path)),
        ]),
      )
    ProtectedPath(path:, protected:) ->
      tool.failure(protected_read_text(path, protected))
      |> tool.with_details(
        json.Object([
          #("error", json.String("protected_path")),
          #("path", json.String(path)),
          #("protected", json.String(protected)),
        ]),
      )
    ProtectionMisconfigured(path:, protected:) ->
      tool.failure(misconfigured_read_text(path, protected))
      |> tool.with_details(
        json.Object([
          #("error", json.String("protection_misconfigured")),
          #("path", json.String(path)),
          #("protected", json.String(protected)),
        ]),
      )
    JailReplaced(path:, root:) -> jail_replaced_outcome(path, root)
    EmptyPath | Unresolvable(..) -> path_outcome(error)
  }
}

/// Produces a tool failure outcome for accesses into jail-replaced host roots.
fn jail_replaced_outcome(path: String, root: String) -> ToolOutcome {
  tool.failure(jail_replaced_text(path, root))
  |> tool.with_details(
    json.Object([
      #("error", json.String("jail_replaced")),
      #("path", json.String(path)),
      #("root", json.String(root)),
    ]),
  )
}

/// The refusal text for a read under a root the jail replaces.
///
/// ## Examples
///
/// ```gleam
/// assert string.contains(fs.jail_replaced_text("/proc/self/environ", "/proc"), "not visible")
/// ```
pub fn jail_replaced_text(path: String, root: String) -> String {
  "permission denied: `"
  <> path
  <> "` is not visible to tools: the jail replaces `"
  <> root
  <> "` with its own, so the host's version is not readable here. No approval "
  <> "or `/add-dir` changes this."
}

/// The refusal text for a read outside the readable roots, naming the two
/// ways to get access. Shared by `fs_read` and the code-mode `fs`/`search`
/// capabilities so a model sees one sentence wherever it is refused.
///
/// `permissions` is accepted by `code_mode` and `bash`, not by `fs_read`, so
/// the text names those two calls. Under the default host reads this is
/// unreachable for an ordinary path: the roots then cover the host.
///
/// ## Examples
///
/// ```gleam
/// assert string.contains(
///   fs.outside_readable_text("../loop"),
///   "permissions.readable_roots",
/// )
/// ```
pub fn outside_readable_text(path: String) -> String {
  "permission denied: `"
  <> path
  <> "` is outside the readable roots. Declare it in "
  <> "`permissions.readable_roots` on a `code_mode` or `bash` call to request "
  <> "approval, or ask the operator to run `/add-dir` with its absolute path."
}

/// The refusal text for a read of a protected path. The jail masks these
/// paths, so no approval, grant or `/add-dir` makes one readable.
///
/// ## Examples
///
/// ```gleam
/// assert string.contains(fs.protected_read_text("/w/.blobs/x", "/w/.blobs"), "protected")
/// ```
pub fn protected_read_text(path: String, protected: String) -> String {
  "permission denied: `"
  <> path
  <> "` resolves at or under the protected path `"
  <> protected
  <> "`. Protected paths are hidden from every jailed process too, and no "
  <> "approval, grant or `/add-dir` makes one readable."
}

/// The refusal text when the protected list cannot be applied to a read,
/// because an entry is not absolute. Refusing is the jail's answer to the
/// same policy, so a read is refused rather than judged against a list that
/// covers nothing.
///
/// ## Examples
///
/// ```gleam
/// assert string.contains(fs.misconfigured_read_text("a", ".git"), "not absolute")
/// ```
pub fn misconfigured_read_text(path: String, protected: String) -> String {
  "permission denied: `"
  <> path
  <> "` was not read because this session's protected-path list "
  <> "is misconfigured — the entry `"
  <> protected
  <> "` is not absolute, so nothing can be judged against it. Ask "
  <> "the operator to fix the session's base policy; no approval or "
  <> "grant widens this."
}

/// Maps an `FsError` to a tool failure outcome.
fn fs_error_outcome(error: FsError) -> ToolOutcome {
  case error {
    tool.FsNotFound(path:) -> tool.failure("file not found: " <> path)
    tool.FsPermissionDenied(path:) ->
      tool.failure("permission denied: " <> path)
    tool.FsFailure(path:, reason:) ->
      tool.failure("filesystem error on " <> path <> ": " <> reason)
  }
}

// Read-only tools ask for exactly a readable workspace; write tools ask
// for a writable one. The fs tools run harness-side and never dispatch
// through the broker, but the declaration still states their needs in
// the policy vocabulary for uniform inspection.
fn read_only_requirements(workspace: String) -> policy.SandboxPolicy {
  tool.read_requirements(workspace)
}

fn workspace_requirements(workspace: String) -> policy.SandboxPolicy {
  tool.write_requirements(workspace)
}
