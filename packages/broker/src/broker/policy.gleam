//// SandboxPolicyV1 as a typed value, plus policy composition.
////
//// The wire shape is frozen in the implementation spec, Part 1.4:
////
//// ```
//// { v:2, writable_roots:[path], readable_roots:[path], protected:[path],
////   network: {mode:"off"} | {mode:"proxy", allow:[host_glob], proxy:addr,
////                      deny?:[host_glob]}
////           | {mode:"full"},
////   limits: {cpu_s, wall_s, mem_bytes, pids, fsize_bytes, output_bytes},
////   env_allow:[name], scratch:"tmpfs"|path,
////   mounts:[{path, access:"ro"|"rw", required:bool}] }
//// ```
////
//// ## `mounts` and version 2
////
//// Version 2 adds `mounts`, the explicit-bind vocabulary of
//// `protocol-change/004`. Under the helper's present base view — the whole
//// host bound read-only — an explicit mount changes nothing a payload can
//// open; the field exists so that a minimal-root base view has something
//// to refuse against instead of breaking code mode in silence. Both
//// decoders refuse unknown keys, so the field could not be added without
//// moving the version, and there is no v1 compatibility path here: a v1
//// document is rejected exactly as a v3 one would be.
////
//// This module mirrors that vocabulary field for field, encodes it via
//// `core/msgpack` in a canonical byte form the Go helper's strict decoder
//// accepts (golden-pinned under `protocol/msgpack-fixtures/`), decodes it
//// totally, and implements composition per design §5.2/§5.3: session base
//// ⊕ tool requirements ⊕ escalation grants, most-restrictive-wins except
//// explicit grants.
////
//// ## Network `proxy` mode
////
//// `NetworkProxy` is part of the frozen wire vocabulary and carries two
//// host lists. `allow` is what egress may reach and `deny` is carved out
//// of it, so one mechanism spells both default-deny with named allows and
//// default-allow (`allow: ["*"]`) with named denies. The `deny` key is
//// optional on the wire and is emitted only when it is non-empty
//// (`protocol-change/137`), so a policy with no denies encodes exactly as
//// it did before the key existed.
////
//// The helper enforces the mode on both platforms: direct sockets are
//// blocked by the layer that enforces `NetworkOff`, and every allowed
//// connection leaves through a per-execution proxy holding this policy's
//// lists. The broker demands both layers by tag (`exec.network_layers_for`),
//// so a report that never mentions the proxy is refused rather than read
//// as applied. Nothing downgrades the mode.
////
//// Everything here is pure.
////
//// ## Flow
////
//// Composition: `compose` → `meet` → `apply_grant` → `shortfall` →
//// `wanted_grants` → `narrow_unenforceable` → `validate`
////
//// Wire: `encode` → `to_msgpack`, and `decode` → `from_msgpack`
////
//// 1. `compose` is the broker's way in: it takes the `meet` of the session base
////    and the tool's requirements, which only ever narrows, field by field
////    through `meet_roots`, `meet_network`, `meet_limits` and `meet_mounts`.
//// 2. `apply_grant` then folds each approved escalation grant over that meet,
////    the one place a policy is widened, and only by what was granted.
//// 3. `shortfall` compares the requirements with the final policy and reports
////    what the tool asked for and did not get as `Narrowing` values.
//// 4. `wanted_grants` turns those narrowings into the grants an escalation
////    would ask a person to approve.
//// 5. `narrow_unenforceable` is where a mode the helper cannot enforce would
////    fail closed; every mode is enforced today, so it returns its policy
////    unchanged. `validate` refuses a policy that is not well formed
////    before dispatch.
//// 6. `encode` and `decode` carry a policy across the wire in the canonical
////    form the helper accepts; `from_msgpack` is total and names the key that
////    broke.

import core/corruption.{type CorruptionReport}
import core/msgpack.{type MsgPackValue}
import gleam/bit_array
import gleam/int
import gleam/list
import gleam/result
import gleam/string

/// The only policy version this broker speaks. A different `v` on the
/// wire is corruption, never tolerated drift (frozen-interface rule).
///
/// Version 2 is `protocol-change/004`'s `mounts` field. Version 1 is not
/// accepted alongside it: an absent `mounts` key would have to mean the
/// empty list, and "the sender said nothing" is not the same claim as
/// "the sender said no mounts" on a wire whose whole purpose is to state
/// filesystem reach explicitly.
pub const version = 2

/// The network policy lattice, ordered `Off < Loopback < Proxy < Full` for
/// composition purposes.
pub type NetworkPolicy {
  /// No network. bwrap unshares the net namespace and seccomp denies
  /// non-AF_UNIX socket creation.
  NetworkOff

  /// The same fresh network namespace as `NetworkOff`, whose `lo` bwrap
  /// brings up, with a seccomp program that also allows IPv4 TCP
  /// sockets, so the processes of one execution can reach each other on
  /// `127.0.0.1` and nothing else. The host's TCP code becomes reachable
  /// from jailed code, which is the cost (`protocol-change/115`). Linux
  /// only: the helper refuses it on Darwin and without bwrap. No tool,
  /// profile or configuration in Loom selects it; an embedding host asks
  /// for it.
  NetworkLoopback

  /// Egress only through a harness-owned proxy. Invariants: `allow` holds
  /// the host globs egress may reach — bare lowercase hostnames,
  /// `*.domain.tld` globs or the lone `*` — and `deny` holds host globs
  /// carved out of that reach, so a longer deny list is a narrower policy.
  /// `proxy` is the proxy address; the empty string means the helper
  /// chooses it per execution, which is the only value configuration sets.
  NetworkProxy(allow: List(String), deny: List(String), proxy: String)

  /// No network restriction.
  NetworkFull
}

/// Resource ceilings. Invariant on every field: non-negative, with `0`
/// meaning "no limit of this kind" — the wire requires every key, so
/// "unlimited" is expressed as zero rather than omission.
pub type Limits {
  Limits(
    /// RLIMIT_CPU seconds for the jailed process.
    cpu_s: Int,
    /// Wall-clock seconds enforced by the helper's supervision timer.
    wall_s: Int,
    /// cgroup v2 `memory.max` bytes.
    mem_bytes: Int,
    /// cgroup v2 `pids.max`.
    pids: Int,
    /// RLIMIT_FSIZE bytes.
    fsize_bytes: Int,
    /// Per-stream stdout/stderr cap enforced by the helper.
    output_bytes: Int,
  )
}

/// Names one field of `Limits`; used by grants and narrowing reports.
pub type LimitField {
  CpuSeconds
  WallSeconds
  MemBytes
  Pids
  FsizeBytes
  OutputBytes
}

/// One limit field under the name the wire and the policy file use.
///
/// The same spelling `SandboxPolicyV1` carries and `client/grants`
/// encodes, so a refusal that names a field names the thing an operator
/// would edit.
///
/// ## Examples
///
/// ```gleam
/// assert policy.limit_field_name(policy.WallSeconds) == "wall_s"
/// ```
///
pub fn limit_field_name(field: LimitField) -> String {
  case field {
    CpuSeconds -> "cpu_s"
    WallSeconds -> "wall_s"
    MemBytes -> "mem_bytes"
    Pids -> "pids"
    FsizeBytes -> "fsize_bytes"
    OutputBytes -> "output_bytes"
  }
}

/// The scratch area given to the jail.
pub type Scratch {
  /// A fresh tmpfs, the most restrictive choice.
  ScratchTmpfs

  /// A bind-mounted host path. Invariant: absolute.
  ScratchPath(path: String)
}

/// Whether an explicit mount is bound read-only or read-write.
pub type MountAccess {
  /// Bound read-only. The weaker of the two, and so the meet.
  MountReadOnly

  /// Bound read-write.
  MountReadWrite
}

/// What the helper does when a mount's source path does not exist on the
/// host.
pub type MountRequirement {
  /// Refuse the execution. Chosen when a missing source would otherwise
  /// produce a jail the caller believes has the path, which fails later
  /// and further from the cause.
  MountRequired

  /// Skip the mount and run anyway.
  MountOptional
}

/// One explicit bind of a host path into the jail, applied after the
/// protected masks and after the scratch mount so it is not shadowed
/// (`protocol-change/004`).
///
/// Invariant, checked by `validate` and by the total decoder: `path` is
/// absolute. Unlike `writable_roots` and `readable_roots`, a mount names
/// one exact path rather than a subtree, so composition matches paths
/// exactly and never by prefix.
pub type Mount {
  Mount(
    /// The host path to bind. Invariant: absolute.
    path: String,
    /// Read-only or read-write.
    access: MountAccess,
    /// What a missing source means.
    requirement: MountRequirement,
  )
}

/// A validated SandboxPolicyV1. Invariants (checked by `validate` and by
/// the total decoder): all paths absolute, all limits non-negative.
pub type SandboxPolicy {
  SandboxPolicy(
    /// Roots the jail may write under. Invariant: absolute paths.
    writable_roots: List(String),
    /// Roots the jail may read under. Invariant: absolute paths.
    readable_roots: List(String),
    /// Paths never writable even inside writable roots (.git internals,
    /// credential files). Invariant: absolute paths.
    protected: List(String),
    /// The network policy.
    network: NetworkPolicy,
    /// Resource ceilings.
    limits: Limits,
    /// Environment variable names the jail's env is constructed from
    /// (allowlist construction, never inheritance).
    env_allow: List(String),
    /// The scratch area.
    scratch: Scratch,
    /// Explicit binds of host paths into the jail. Invariant: absolute
    /// paths.
    mounts: List(Mount),
  )
}

/// Why a policy value failed validation before encoding or dispatch.
pub type PolicyError {
  /// A root, protected, or scratch path is not absolute.
  RelativePath(path: String)

  /// A limit field is negative.
  NegativeLimit(field: LimitField, value: Int)

  /// Scratch names the literal host root. Landlock has no deny rules
  /// (its grants union, and never subtract), so a host-path scratch of
  /// "/" grants read-write over the entire filesystem at that layer
  /// regardless of what the mount layer does — narrowing belongs here,
  /// before the policy ever reaches the wire, not in the mount layer
  /// (which is right to bind exactly what the policy says; see 4b4983d
  /// and packages/sandbox/CLAUDE.md's Landlock layering note).
  ScratchIsRoot

  /// A mount and a protected entry name overlapping regions, in either
  /// direction. Neither platform can honour both: on Linux a mount under
  /// a protected directory is bound onto the read-only tmpfs the mask
  /// installed and bubblewrap exits 1 with a bare "Read-only file
  /// system", while a mount covering a protected file re-exposes it; on
  /// Darwin the trailing denies win and the mount does nothing. Refusing
  /// the pair here is what keeps the two platforms saying the same thing
  /// about the same policy.
  MountOverlapsProtected(mount: String, protected: String)

  /// Two mounts name the same path. Composition takes a mount's access
  /// from the entry it finds for that path, and the emitters bind a
  /// region once, so a repeated path has no single answer to what the
  /// jail should do with it.
  DuplicateMount(path: String)

  /// A mount path ends in a slash. Neither side canonicalizes a mount
  /// path, so "/a/" and "/a" would be two entries here and one region in
  /// the helper, which is the duplicate above wearing a different
  /// spelling.
  MountPathTrailingSlash(path: String)

  /// A mount path contains a ".." segment. The path is compared by
  /// component against protected entries and roots before anything
  /// resolves it, so a ".." would let a mount claim one region and bind
  /// another.
  MountPathParentSegment(path: String)

  /// A readable root, a writable root or a host-path scratch contains a
  /// ".." segment (`protocol-change/124`). `covers` compares roots as
  /// text, so `/w/..` is kept under a plane root `/w`, and the helper
  /// cleans it to `/` when it builds the jail, which grants more than
  /// the plane holds. A scratch of `/x/..` reaches the same whole-
  /// filesystem Landlock grant as `ScratchIsRoot` once cleaned. Only
  /// the ".." segment is refused: `.`, `//` and a trailing slash name
  /// the same region and never widen. The test is lexical and judges
  /// bytes.
  RootPathParentSegment(path: String)

  /// A read-only mount names a writable root or an ancestor of one
  /// (`protocol-change/057`). The two platforms disagree about what that
  /// document means. On Linux every explicit mount is emitted after every
  /// grant, so the read-only bind lands on top of the writable one and the
  /// root comes out read-only in the jail; a mount of `/` also puts the
  /// host's `/proc`, `/dev` and `/tmp` back over the fresh ones. On
  /// Darwin a mount is only an allow rule, so the root stays writable.
  /// Neither reading is what a sender who named both meant, which is the
  /// argument that refuses a mount overlapping a protected entry too.
  MountShadowsWritableRoot(mount: String, writable_root: String)
}

/// One explicit widening of a policy, granted by an approval. Grants are
/// the only way composition ever widens anything.
pub type Grant {
  /// Adds a writable root.
  GrantWritableRoot(path: String)

  /// Adds a readable root.
  GrantReadableRoot(path: String)

  /// Widens the network policy up the lattice (never narrows).
  GrantNetwork(network: NetworkPolicy)

  /// Adds an environment variable to the allowlist.
  GrantEnv(name: String)

  /// Raises one limit (`0` grants "unlimited").
  GrantLimit(field: LimitField, value: Int)

  /// Replaces the scratch choice, e.g. granting a host path.
  GrantScratch(scratch: Scratch)
}

/// One place where composition gave a tool less than it asked for. The
/// list of narrowings *is* the policy diff an escalation surfaces
/// ("wants: network to registry.npmjs.org"), convertible to the grants
/// that would satisfy it via `wanted_grants`.
pub type Narrowing {
  /// A requested writable root is not covered by the composed policy.
  NarrowedWritableRoot(path: String)

  /// A requested readable root is not covered by the composed policy.
  NarrowedReadableRoot(path: String)

  /// The requested network policy exceeds the composed one.
  NarrowedNetwork(wanted: NetworkPolicy, granted: NetworkPolicy)

  /// A requested environment variable was not allowed.
  NarrowedEnv(name: String)

  /// A requested limit exceeds the composed ceiling.
  NarrowedLimit(field: LimitField, wanted: Int, granted: Int)

  /// The requested scratch choice was replaced by tmpfs.
  NarrowedScratch(wanted: Scratch)

  /// A requested mount is not carried by the composed policy, either
  /// because the base does not name that path at all or because the base
  /// binds it read-only and the requirement asked for read-write.
  NarrowedMount(wanted: Mount)
}

/// A restrictive default: nothing readable or writable beyond the given
/// workspace, network off, tmpfs scratch, no environment, and moderate
/// limits. A starting point for session bases; callers widen explicitly.
///
/// ## Examples
///
/// ```gleam
/// assert policy.workspace_default("/work").network == policy.NetworkOff
/// ```
///
pub fn workspace_default(workspace: String) -> SandboxPolicy {
  SandboxPolicy(
    writable_roots: [workspace],
    readable_roots: [workspace],
    protected: [],
    network: NetworkOff,
    limits: Limits(
      cpu_s: 300,
      wall_s: 600,
      mem_bytes: 2_147_483_648,
      pids: 512,
      fsize_bytes: 1_073_741_824,
      output_bytes: 4_194_304,
    ),
    env_allow: ["PATH", "HOME", "LANG", "TERM"],
    scratch: ScratchTmpfs,
    mounts: [],
  )
}

/// What a session lease's standard output *is*, which decides whether the
/// helper's per-stream output cap may stay on it.
///
/// The type names the role of the stream rather than the flag it sets,
/// because the role is what a caller knows and the cap is a consequence.
/// An extension host's stdout is a log: diagnostics nobody parses, where
/// the 4 MiB per-stream cap truncating a chatty node loses nothing the
/// session depends on and bounds what a runaway node can pour into the
/// relay. A language server's stdout is its wire: every JSON-RPC reply
/// and notification rides it for the whole session, so a cap sized for
/// one command's output would, some hours in, stop the stream mid-frame
/// and leave a live server that can never answer again. A third role
/// would be a third variant, decided here rather than at a call site.
pub type LeaseOutput {
  /// The stream is a log. `output_bytes` passes through from the base,
  /// so the helper's per-stream cap still applies.
  OutputIsLog

  /// The stream is the lease's protocol. `output_bytes` is zeroed,
  /// which the helper reads as "no cap of its own".
  OutputIsWire
}

/// The base policy for a jailed process held open for the session — an
/// extension host, a language server — rather than one that runs a
/// command and exits: the base with `wall_s` and `cpu_s` at zero, and
/// `output_bytes` at zero too when the output is a wire.
///
/// The zeros go on the *base* because of how composition treats them.
/// Limits meet with `0` as "unlimited", so a base zero leaves the field
/// to whatever the requirements carry and a requirements zero against a
/// non-zero base takes the base's number. Asking for unlimited in the
/// requirements alone is therefore a narrowing: `shortfall` reports it
/// as `NarrowedLimit(wanted: 0, granted: 600)`, and a clearance under
/// `RefuseNarrowed` refuses the whole lease. With the zeros on the base,
/// a requirements policy that also carries zeros composes to zeros with
/// nothing narrowed.
///
/// The zero wall does not make a lease unbounded. What bounds it is the
/// pooled budget deadline its clearance carries (`budget.deadline_ms`,
/// enforced at the relay), which the caller sets to the lease's
/// lifetime; the zero only stops the helper's own wall timer and
/// RLIMIT_CPU from killing it sooner, at numbers sized for one command.
/// Every other field is passed through untouched — the roots, the
/// protected paths, the network mode, the environment allowlist, and in
/// particular `mem_bytes`, `pids` and `fsize_bytes`, so a lease is held
/// to the same memory and process ceilings as any execution.
///
/// ## Examples
///
/// ```gleam
/// let base = policy.workspace_default("/work")
/// let lease = policy.session_lease(base, policy.OutputIsWire)
/// assert lease.limits.wall_s == 0
/// assert lease.limits.output_bytes == 0
/// ```
///
pub fn session_lease(
  base: SandboxPolicy,
  output: LeaseOutput,
) -> SandboxPolicy {
  // Pick output byte limits based on whether output goes to logs or wire.
  let output_bytes = case output {
    OutputIsLog -> base.limits.output_bytes
    OutputIsWire -> 0
  }

  SandboxPolicy(
    ..base,
    limits: Limits(..base.limits, wall_s: 0, cpu_s: 0, output_bytes:),
  )
}

/// Checks the invariants the wire shape demands: absolute paths
/// everywhere, no `..` segment in a readable root, writable root or
/// scratch path (`RootPathParentSegment`, `protocol-change/124`),
/// non-negative limits, a scratch that does not clean to the host root
/// (`ScratchIsRoot` — issue #59, and `//` and `/.` count as the root; see
/// the module doc's layering note in `packages/sandbox/CLAUDE.md`), and a mount list that names
/// each region once, canonically, never a region a protected entry
/// also names, and never a read-only region at or above a writable root
/// (`MountShadowsWritableRoot`, `protocol-change/057`).
///
/// The mount checks are here rather than in the emitters because the
/// broker validates the *composed* policy before dispatch. A base
/// carrying a mount and a tool requirement carrying a protected entry
/// over the same region each validate on their own and contradict each
/// other only once composed, so this is the one place that sees the
/// contradiction at all.
///
/// ## Examples
///
/// ```gleam
/// assert policy.validate(policy.workspace_default("/work")) == Ok(Nil)
/// ```
///
pub fn validate(policy: SandboxPolicy) -> Result(Nil, PolicyError) {
  use _ <- result.try(refuse_scratch_root(policy.scratch))

  // This runs before the absolute-path check, so a relative root that
  // also spells ".." reports RootPathParentSegment and not RelativePath.
  use _ <- result.try(refuse_parent_segment_roots(policy))
  let paths =
    list.flatten([
      policy.writable_roots,
      policy.readable_roots,
      policy.protected,
      case policy.scratch {
        ScratchTmpfs -> []
        ScratchPath(path:) -> [path]
      },
      list.map(policy.mounts, fn(mount) { mount.path }),
    ])
  use _ <- result.try(
    list.try_each(paths, fn(path) {
      case string.starts_with(path, "/") {
        True -> Ok(Nil)
        False -> Error(RelativePath(path:))
      }
    }),
  )
  use _ <- result.try(refuse_uncanonical_mounts(policy.mounts))
  use _ <- result.try(refuse_duplicate_mounts(policy.mounts))
  use _ <- result.try(refuse_mounts_over_protected(
    policy.mounts,
    policy.protected,
  ))
  use _ <- result.try(refuse_read_only_mounts_over_writable_roots(
    policy.mounts,
    policy.writable_roots,
  ))
  list.try_each(limit_fields(), fn(field) {
    let value = limit_get(policy.limits, field)

    // Refuse negative limits on all fields.
    case value < 0 {
      True -> Error(NegativeLimit(field:, value:))
      False -> Ok(Nil)
    }
  })
}

/// A scratch of the literal host root would make Landlock grant
/// read-write over the whole filesystem (issue #59): Landlock has no
/// deny rules, so nothing at that layer can carve a hole back out of
/// "/". Refusing it here — at the one place every policy passes through
/// before dispatch — keeps the mount layer free to go on binding exactly
/// what the policy names, which is its own job (4b4983d), and makes sure
/// the policy never names this.
fn refuse_scratch_root(scratch: Scratch) -> Result(Nil, PolicyError) {
  case scratch {
    // A path with no named segment cleans to the root however it is
    // spelled, so "//" and "/." are the root too.
    ScratchPath(path:) ->
      case string.starts_with(path, "/") && !has_named_segment(path) {
        True -> Error(ScratchIsRoot)
        False -> Ok(Nil)
      }

    ScratchTmpfs -> Ok(Nil)
  }
}

// Whether any segment of the path is neither empty nor ".". The walk
// reads bytes, as the meet's prefix test and the helper's cleaning do.
fn has_named_segment(path: String) -> Bool {
  list.any(byte_segments(path), fn(segment) {
    segment != <<>> && segment != <<".">>
  })
}

// Whether any segment of the path is "..", judged by bytes. A split of
// the text would match grapheme clusters, and a slash followed by a
// combining mark is one cluster, so a ".." segment before such a mark
// would pass while the helper cleans it away.
fn has_parent_segment(path: String) -> Bool {
  list.contains(byte_segments(path), <<"..">>)
}

// The path's segments as byte strings, split at every slash byte.
fn byte_segments(path: String) -> List(BitArray) {
  segment_bytes(bit_array.from_string(path), <<>>, [])
}

/// Accumulates the bytes of the current segment and closes it at a slash.
fn segment_bytes(
  bytes: BitArray,
  segment: BitArray,
  done: List(BitArray),
) -> List(BitArray) {
  case bytes {
    <<>> -> [segment, ..done]

    <<"/", rest:bits>> -> segment_bytes(rest, <<>>, [segment, ..done])

    <<byte, rest:bits>> -> segment_bytes(rest, <<segment:bits, byte>>, done)

    _unaligned -> [segment, ..done]
  }
}

/// A root that spells ".." is kept by the meet's text prefix test under
/// a plane root it lies outside once the helper cleans it, and a scratch
/// that spells it can reach the root. Only ".." is refused, because
/// ".", "//" and a trailing slash never widen and an honest daemon with
/// HOME=/ produces "//.loom/vm" (`protocol-change/124`).
fn refuse_parent_segment_roots(
  policy: SandboxPolicy,
) -> Result(Nil, PolicyError) {
  let paths =
    list.flatten([
      policy.readable_roots,
      policy.writable_roots,
      case policy.scratch {
        ScratchTmpfs -> []
        ScratchPath(path:) -> [path]
      },
    ])

  list.try_each(paths, fn(path) {
    case has_parent_segment(path) {
      True -> Error(RootPathParentSegment(path:))
      False -> Ok(Nil)
    }
  })
}

/// Refuses uncanonical mount paths containing trailing slashes or parent segments.
fn refuse_uncanonical_mounts(mounts: List(Mount)) -> Result(Nil, PolicyError) {
  list.try_each(mounts, fn(mount) {
    use _ <- result.try({
      // Refuse trailing slashes on non-root mount paths.
      case mount.path != "/" && string.ends_with(mount.path, "/") {
        True -> Error(MountPathTrailingSlash(path: mount.path))
        False -> Ok(Nil)
      }
    })

    // Refuse parent segment navigation inside mount paths.
    case has_parent_segment(mount.path) {
      True -> Error(MountPathParentSegment(path: mount.path))
      False -> Ok(Nil)
    }
  })
}

/// Refuses duplicate mount paths within the mount list.
fn refuse_duplicate_mounts(mounts: List(Mount)) -> Result(Nil, PolicyError) {
  case mounts {
    [] -> Ok(Nil)
    [mount, ..rest] ->
      case list.any(rest, fn(other) { other.path == mount.path }) {
        True -> Error(DuplicateMount(path: mount.path))
        False -> refuse_duplicate_mounts(rest)
      }
  }
}

/// Refuses mounts that overlap or contain protected filesystem paths.
fn refuse_mounts_over_protected(
  mounts: List(Mount),
  protected: List(String),
) -> Result(Nil, PolicyError) {
  list.try_each(mounts, fn(mount) {
    list.try_each(protected, fn(entry) {
      case
        covers(root: entry, path: mount.path)
        || covers(root: mount.path, path: entry)
      {
        True ->
          Error(MountOverlapsProtected(mount: mount.path, protected: entry))
        False -> Ok(Nil)
      }
    })
  })
}

/// Refuses read-only mounts configured at or above writable roots.
fn refuse_read_only_mounts_over_writable_roots(
  mounts: List(Mount),
  writable_roots: List(String),
) -> Result(Nil, PolicyError) {
  list.try_each(mounts, fn(mount) {
    case mount.access {
      MountReadWrite -> Ok(Nil)
      MountReadOnly ->
        list.try_each(writable_roots, fn(root) {
          case covers(root: mount.path, path: root) {
            True ->
              Error(MountShadowsWritableRoot(
                mount: mount.path,
                writable_root: root,
              ))
            False -> Ok(Nil)
          }
        })
    }
  })
}

// --- composition --------------------------------------------------------

/// Composes a session base policy with a tool's requirements and any
/// escalation grants: `base ⊕ requirements ⊕ grants`.
///
/// Most-restrictive-wins everywhere except grants: the result is the
/// meet of base and requirements (root coverage intersected, network
/// lattice meet, per-field limit minimum with `0` as unlimited,
/// environment intersection, protected paths unioned, mounts intersected
/// by path, differing scratch collapsing to tmpfs), then each grant
/// explicitly widens it. The
/// returned narrowings report every requirement the final policy does
/// not satisfy — an empty list means the tool got everything it asked
/// for.
///
/// ## Examples
///
/// ```gleam
/// let base = policy.workspace_default("/work")
/// assert policy.compose(base, base, []) == #(base, [])
/// ```
///
pub fn compose(
  base base: SandboxPolicy,
  requirements requirements: SandboxPolicy,
  grants grants: List(Grant),
) -> #(SandboxPolicy, List(Narrowing)) {
  let met = meet(base, requirements)
  let final = list.fold(grants, met, apply_grant)
  #(final, shortfall(requirements, final))
}

/// Converts narrowings into the grants that would satisfy them — the
/// "policy diff wanted" attached to an escalation.
///
/// A `NarrowedMount` yields no grant, so the list this returns can be
/// shorter than the list it is given. That is deliberate rather than an
/// omission: `protocol-change/004` declines to introduce a `GrantMount`
/// because a grant reaches the approval path, and #243 has not settled
/// which principal a prompt goes to under a shared daemon. A mount the
/// session base does not carry is an in-band refusal, and the reach a
/// session has is decided before it starts.
///
/// ## Examples
///
/// ```gleam
/// assert policy.wanted_grants([policy.NarrowedEnv("CC")])
///   == [policy.GrantEnv("CC")]
/// ```
///
pub fn wanted_grants(narrowings: List(Narrowing)) -> List(Grant) {
  list.filter_map(narrowings, fn(narrowing) {
    case narrowing {
      NarrowedWritableRoot(path:) -> Ok(GrantWritableRoot(path:))
      NarrowedReadableRoot(path:) -> Ok(GrantReadableRoot(path:))
      NarrowedNetwork(wanted:, granted: _) -> Ok(GrantNetwork(network: wanted))
      NarrowedEnv(name:) -> Ok(GrantEnv(name:))
      NarrowedLimit(field:, wanted:, granted: _) ->
        Ok(GrantLimit(field:, value: wanted))
      NarrowedScratch(wanted:) -> Ok(GrantScratch(scratch: wanted))
      NarrowedMount(wanted: _) -> Error(Nil)
    }
  })
}

/// Downgrades any part of a policy whose enforcement the helper cannot
/// provide to its nearest enforceable, more restrictive form, reporting
/// each downgrade as a `Narrowing` (see the module doc).
///
/// Today it downgrades nothing: the helper enforces every network mode,
/// proxy included, so the policy comes back with no narrowings. The
/// function stays because it is where such a rule belongs. Proxy was
/// downgraded here to `NetworkOff` before the helper could enforce it,
/// and a mode that loses its enforcement fails closed the same way
/// rather than running wider than requested.
///
/// ## Examples
///
/// ```gleam
/// assert policy.narrow_unenforceable(policy.workspace_default("/w"))
///   == #(policy.workspace_default("/w"), [])
/// ```
///
pub fn narrow_unenforceable(
  policy: SandboxPolicy,
) -> #(SandboxPolicy, List(Narrowing)) {
  case policy.network {
    // Loopback is enforceable where the helper can enforce it (Linux
    // under bwrap) and the helper refuses it everywhere else, so there
    // is no narrower form to fall back to here.
    NetworkOff | NetworkLoopback | NetworkFull -> #(policy, [])

    // Proxy is enforced by the helper's direct block and per-execution
    // proxy, so the policy is dispatched as requested.
    NetworkProxy(..) -> #(policy, [])
  }
}

/// Computes the lattice meet of two sandbox policies.
fn meet(base: SandboxPolicy, requirements: SandboxPolicy) -> SandboxPolicy {
  SandboxPolicy(
    writable_roots: meet_roots(base.writable_roots, requirements.writable_roots),
    readable_roots: meet_roots(base.readable_roots, requirements.readable_roots),
    protected: union(base.protected, requirements.protected),
    network: meet_network(base.network, requirements.network),
    limits: meet_limits(base.limits, requirements.limits),
    env_allow: intersect(base.env_allow, requirements.env_allow),
    scratch: case base.scratch == requirements.scratch {
      True -> base.scratch
      False -> ScratchTmpfs
    },
    mounts: meet_mounts(base.mounts, requirements.mounts),
  )
}

/// Computes the meet of mount lists across two policies.
fn meet_mounts(base: List(Mount), requested: List(Mount)) -> List(Mount) {
  list.filter_map(requested, fn(want) {
    case list.find(base, fn(have) { have.path == want.path }) {
      Ok(have) ->
        Ok(Mount(
          path: want.path,
          access: meet_access(have.access, want.access),
          requirement: join_requirement(have.requirement, want.requirement),
        ))
      Error(Nil) -> Error(Nil)
    }
  })
}

/// Computes the meet of two mount access levels, selecting the more restrictive.
fn meet_access(left: MountAccess, right: MountAccess) -> MountAccess {
  case left, right {
    MountReadWrite, MountReadWrite -> MountReadWrite
    MountReadWrite, MountReadOnly -> MountReadOnly
    MountReadOnly, MountReadWrite -> MountReadOnly
    MountReadOnly, MountReadOnly -> MountReadOnly
  }
}

/// Computes the join of two mount requirements, choosing required if either is required.
fn join_requirement(
  left: MountRequirement,
  right: MountRequirement,
) -> MountRequirement {
  case left, right {
    MountRequired, MountRequired -> MountRequired
    MountRequired, MountOptional -> MountRequired
    MountOptional, MountRequired -> MountRequired
    MountOptional, MountOptional -> MountOptional
  }
}

// Requested roots the base actually covers. Coverage is prefix-aware:
// base root "/work" covers requested "/work/sub". The result is the
// requested (narrower) roots, so a tool asking for less than the base
// gets exactly what it asked for.
fn meet_roots(base: List(String), requested: List(String)) -> List(String) {
  list.filter(requested, fn(path) { covered_by(path, base) })
}

// Whether some root in `roots` is `path` itself or a path-prefix of it.
fn covered_by(path: String, roots: List(String)) -> Bool {
  list.any(roots, fn(root) { covers(root:, path:) })
}

/// Whether `root` is `path` itself or a path-**component** prefix of it,
/// with `"/"` covering everything.
///
/// Component-wise is the whole point: `/workspace` merely shares a
/// textual prefix with `/work` and is not covered by it, and `.gitx/file`
/// is not under `.git`. Composition (`meet_roots`), the jail's
/// reachability checks (`codemode/launch`) and the harness-side
/// protected-path refusal (`tools/fs.resolve_writable`) all ask exactly
/// this question, so they ask it of one function: three textual copies
/// were three places a fix could land in two of.
///
/// Matching is **byte-exact**, and deliberately so. A case-insensitive
/// filesystem would let `/WORK/x` escape a `/work` root here, but the
/// enforced target is Linux — the jail is bwrap, Landlock and seccomp —
/// and inventing a case fold would make this predicate disagree with the
/// kernel that actually enforces the same boundary.
///
/// ## Examples
///
/// ```gleam
/// assert policy.covers(root: "/work", path: "/work/sub")
/// assert !policy.covers(root: "/work", path: "/workspace")
/// ```
///
pub fn covers(root root: String, path path: String) -> Bool {
  root == "/" || root == path || string.starts_with(path, root <> "/")
}

/// Where a "tmpfs" scratch policy mounts its scratch area inside the jail.
/// Mirrors `ScratchMount` in `packages/sandbox/internal/jail/bwrap.go`.
pub const jail_scratch_mount = "/tmp"

/// The roots the jail replaces with its own, so the host's versions are
/// never visible to a jailed process: a fresh procfs at `/proc`, a minimal
/// device tree at `/dev` (both in `packages/sandbox/internal/jail/bwrap.go`,
/// the `--proc` and `--dev` mounts) and the scratch tmpfs at `/tmp`.
///
/// This is a list of replaced roots, not of masks. It must not be added to
/// `SandboxPolicy.protected`: bwrap refuses a mask laid over these. Native
/// reads consult it instead (`tools/fs`), so the harness's own tools do not
/// read the host's `/proc/self/environ` through a path no jailed command can
/// see. A path under the session workspace is exempt, since a workspace may
/// itself live under `/tmp`.
pub const jail_replaced_roots = ["/proc", "/dev", jail_scratch_mount]

/// Computes the meet of two network policies, keeping the narrower access mode.
fn meet_network(
  base: NetworkPolicy,
  requested: NetworkPolicy,
) -> NetworkPolicy {
  case base, requested {
    NetworkOff, _ | _, NetworkOff -> NetworkOff
    NetworkFull, other -> other
    other, NetworkFull -> other

    // Loopback and proxy are incomparable: a proxy grant is bounded by a
    // host allowlist and loopback is a host TCP stack, so neither covers
    // the other. A meet must never hand out what the base did not grant,
    // so the pair yields off, which reports a narrowing and leads to an
    // explicit grant.
    NetworkLoopback, NetworkProxy(..) | NetworkProxy(..), NetworkLoopback ->
      NetworkOff
    NetworkLoopback, NetworkLoopback -> NetworkLoopback
    NetworkProxy(allow: base_allow, deny: base_deny, proxy: base_proxy),
      NetworkProxy(allow: requested_allow, deny: requested_deny, proxy: _)
    ->
      // Allow lists intersect and deny lists are united. That is the
      // exact meet here: a host must be allowed by both and refused by
      // neither, and one refusal from either side is enough to refuse it.
      // The base's proxy address wins, because the harness owns the proxy
      // and a tool requirement must not redirect egress elsewhere.
      NetworkProxy(
        allow: intersect(base_allow, requested_allow),
        deny: union(base_deny, requested_deny),
        proxy: base_proxy,
      )
  }
}

/// Computes the join of two network policies, widening access mode.
///
/// For two proxy policies the allow lists are united. The deny lists
/// cannot simply be united or intersected: a host glob pair is not closed
/// under set union, so the join takes the closest flat pair that never
/// admits more than the two sides admit together. The invariant is that a
/// deny glob either side still holds stays held unless the other side names
/// that exact glob in its allow list. Intersecting the deny lists once did,
/// and a grant with an empty deny list wiped the base's denies: under
/// `allow = ["*"]`, `deny = ["payroll.corp.com"]`, approving a grant for one
/// unrelated host admitted the payroll host, which neither side permitted.
///
/// A `*` in a grant is not the exact glob `payroll.corp.com`, so it lifts
/// no deny: a grant of everything means every host the base does not deny.
/// The proxy address is kept unless unconfigured.
fn join_network(
  current: NetworkPolicy,
  granted: NetworkPolicy,
) -> NetworkPolicy {
  // Join the two network policies.
  case current, granted {
    NetworkFull, _ | _, NetworkFull -> NetworkFull
    NetworkOff, other -> other
    other, NetworkOff -> other
    NetworkLoopback, other -> other
    other, NetworkLoopback -> other
    NetworkProxy(allow: current_allow, deny: current_deny, proxy: current_proxy),
      NetworkProxy(
        allow: granted_allow,
        deny: granted_deny,
        proxy: granted_proxy,
      )
    -> {
      // The proxy address is kept unless unconfigured.
      let proxy = case current_proxy {
        "" -> granted_proxy
        _ -> current_proxy
      }

      NetworkProxy(
        allow: union(current_allow, granted_allow),
        deny: union(
          denies_still_held(current_deny, granted_allow),
          denies_still_held(granted_deny, current_allow),
        ),
        proxy: proxy,
      )
    }
  }
}

// The deny globs one side still holds after a join: every one of its
// denies except those the other side explicitly allows by the same glob.
fn denies_still_held(
  denied: List(String),
  other_allows: List(String),
) -> List(String) {
  list.filter(denied, fn(glob) { !list.contains(other_allows, glob) })
}

/// Computes the meet of limits structures across all resource fields.
fn meet_limits(base: Limits, requested: Limits) -> Limits {
  Limits(
    cpu_s: meet_limit(base.cpu_s, requested.cpu_s),
    wall_s: meet_limit(base.wall_s, requested.wall_s),
    mem_bytes: meet_limit(base.mem_bytes, requested.mem_bytes),
    pids: meet_limit(base.pids, requested.pids),
    fsize_bytes: meet_limit(base.fsize_bytes, requested.fsize_bytes),
    output_bytes: meet_limit(base.output_bytes, requested.output_bytes),
  )
}

/// Computes the meet of two limit values with zero representing unlimited.
fn meet_limit(a: Int, b: Int) -> Int {
  case a, b {
    0, other -> other
    other, 0 -> other
    _, _ -> int.min(a, b)
  }
}

// Per-field join with 0 as "unlimited": granting 0 lifts the cap.
fn join_limit(a: Int, b: Int) -> Int {
  case a == 0 || b == 0 {
    True -> 0
    False -> int.max(a, b)
  }
}

/// Applies an escalation grant to a policy, widening its permissions.
fn apply_grant(policy: SandboxPolicy, grant: Grant) -> SandboxPolicy {
  // Apply the specific grant type.
  case grant {
    GrantWritableRoot(path:) -> {
      let writable_roots = union(policy.writable_roots, [path])
      SandboxPolicy(..policy, writable_roots:)
    }
    GrantReadableRoot(path:) -> {
      let readable_roots = union(policy.readable_roots, [path])
      SandboxPolicy(..policy, readable_roots:)
    }
    GrantNetwork(network:) -> {
      let network = join_network(policy.network, network)
      SandboxPolicy(..policy, network:)
    }
    GrantEnv(name:) -> {
      let env_allow = union(policy.env_allow, [name])
      SandboxPolicy(..policy, env_allow:)
    }
    GrantLimit(field:, value:) -> {
      let current = limit_get(policy.limits, field)
      let limits = limit_set(policy.limits, field, join_limit(current, value))
      SandboxPolicy(..policy, limits:)
    }
    GrantScratch(scratch:) -> SandboxPolicy(..policy, scratch:)
  }
}

/// Computes the shortfall between requested requirements and the final policy.
fn shortfall(
  requirements: SandboxPolicy,
  final: SandboxPolicy,
) -> List(Narrowing) {
  let writable =
    requirements.writable_roots
    |> list.filter(fn(path) { !covered_by(path, final.writable_roots) })
    |> list.map(fn(path) { NarrowedWritableRoot(path:) })
  let readable =
    requirements.readable_roots
    |> list.filter(fn(path) { !covered_by(path, final.readable_roots) })
    |> list.map(fn(path) { NarrowedReadableRoot(path:) })

  // Network requirements must not widen granted network access.
  let network = case network_exceeds(requirements.network, final.network) {
    True -> [
      NarrowedNetwork(wanted: requirements.network, granted: final.network),
    ]
    False -> []
  }

  let env =
    requirements.env_allow
    |> list.filter(fn(name) { !list.contains(final.env_allow, name) })
    |> list.map(fn(name) { NarrowedEnv(name:) })
  let limits =
    list.filter_map(limit_fields(), fn(field) {
      let wanted = limit_get(requirements.limits, field)
      let granted = limit_get(final.limits, field)

      // Check if requested limit exceeds granted limit.
      case limit_exceeds(wanted, granted) {
        True -> Ok(NarrowedLimit(field:, wanted:, granted:))
        False -> Error(Nil)
      }
    })

  // Scratch directory changes represent a shortfall if unmet.
  let scratch = case requirements.scratch == final.scratch {
    True -> []
    False -> [NarrowedScratch(wanted: requirements.scratch)]
  }

  let mounts =
    requirements.mounts
    |> list.filter(fn(want) { !mount_satisfied(want, final.mounts) })
    |> list.map(fn(want) { NarrowedMount(wanted: want) })
  list.flatten([writable, readable, network, env, limits, scratch, mounts])
}

/// Checks whether a required mount is satisfied by the final mount list.
fn mount_satisfied(want: Mount, final: List(Mount)) -> Bool {
  list.any(final, fn(have) {
    have.path == want.path
    && case want.access, have.access {
      MountReadWrite, MountReadOnly -> False
      MountReadWrite, MountReadWrite -> True
      MountReadOnly, MountReadOnly -> True
      MountReadOnly, MountReadWrite -> True
    }
  })
}

/// Returns whether requested network access exceeds granted network access.
fn network_exceeds(wanted: NetworkPolicy, granted: NetworkPolicy) -> Bool {
  case wanted, granted {
    NetworkOff, _ -> False
    _, NetworkFull -> False
    NetworkFull, _ -> True

    // A host allowlist does not bound loopback: the proxy reaches the
    // listed hosts and nothing on 127.0.0.1. So a loopback request
    // exceeds a proxy grant, in step with the approval ceiling.
    NetworkLoopback, NetworkOff | NetworkLoopback, NetworkProxy(..) -> True
    NetworkLoopback, NetworkLoopback -> False
    NetworkProxy(..), NetworkOff -> True
    NetworkProxy(..), NetworkLoopback -> True
    NetworkProxy(allow: wanted_allow, deny: wanted_deny, ..),
      NetworkProxy(allow: granted_allow, deny: granted_deny, ..)
    ->
      !proxy_stays_within(
        wanted_allow,
        wanted_deny,
        granted_allow,
        granted_deny,
      )
  }
}

/// Whether a wanted proxy policy reaches no host a granted one refuses.
///
/// The lists are compared as exact strings, as composition compares them,
/// and the answer is cautious in the direction that keeps a refusal from
/// widening: every wanted allow must be listed in the grant, and every
/// entry the grant denies must be denied by the wanted side too, since a
/// deny glob can remove hosts out from under an allow glob that matches
/// it as a string. A wanted deny longer than the granted one widens
/// nothing and is not consulted.
fn proxy_stays_within(
  wanted_allow: List(String),
  wanted_deny: List(String),
  granted_allow: List(String),
  granted_deny: List(String),
) -> Bool {
  let allowed =
    list.all(wanted_allow, fn(host) { list.contains(granted_allow, host) })
  let denied =
    list.all(granted_deny, fn(host) { list.contains(wanted_deny, host) })
  allowed && denied
}

/// Returns whether requested limit is looser than granted limit with 0 as unlimited.
fn limit_exceeds(wanted: Int, granted: Int) -> Bool {
  case wanted, granted {
    _, 0 -> False
    0, _ -> True
    _, _ -> wanted > granted
  }
}

fn limit_fields() -> List(LimitField) {
  [CpuSeconds, WallSeconds, MemBytes, Pids, FsizeBytes, OutputBytes]
}

/// Extracts the value of a specific limit field.
fn limit_get(limits: Limits, field: LimitField) -> Int {
  case field {
    CpuSeconds -> limits.cpu_s
    WallSeconds -> limits.wall_s
    MemBytes -> limits.mem_bytes
    Pids -> limits.pids
    FsizeBytes -> limits.fsize_bytes
    OutputBytes -> limits.output_bytes
  }
}

/// Sets the value of a specific limit field.
fn limit_set(limits: Limits, field: LimitField, value: Int) -> Limits {
  case field {
    CpuSeconds -> Limits(..limits, cpu_s: value)
    WallSeconds -> Limits(..limits, wall_s: value)
    MemBytes -> Limits(..limits, mem_bytes: value)
    Pids -> Limits(..limits, pids: value)
    FsizeBytes -> Limits(..limits, fsize_bytes: value)
    OutputBytes -> Limits(..limits, output_bytes: value)
  }
}

// Order-preserving set union / intersection over small lists. Policies
// hold a handful of entries; linear scans beat pulling in a set type
// that would lose ordering determinism for the canonical encoding.
fn union(left: List(String), right: List(String)) -> List(String) {
  let missing = list.filter(right, fn(item) { !list.contains(left, item) })
  list.append(left, missing)
}

fn intersect(left: List(String), right: List(String)) -> List(String) {
  list.filter(left, fn(item) { list.contains(right, item) })
}

// --- wire codec ---------------------------------------------------------

/// The policy as a msgpack value in the frozen wire vocabulary. Map keys
/// are emitted in sorted order and `core/msgpack` encodes canonically,
/// so equal policies always produce identical bytes (golden-pinned in
/// `protocol/msgpack-fixtures/policy_v2_1.bin`).
pub fn to_msgpack(policy: SandboxPolicy) -> MsgPackValue {
  msgpack.MapValue([
    #(msgpack.StringValue("env_allow"), string_array(policy.env_allow)),
    #(msgpack.StringValue("limits"), limits_to_msgpack(policy.limits)),
    #(
      msgpack.StringValue("mounts"),
      msgpack.ArrayValue(list.map(policy.mounts, mount_to_msgpack)),
    ),
    #(msgpack.StringValue("network"), network_to_msgpack(policy.network)),
    #(msgpack.StringValue("protected"), string_array(policy.protected)),
    #(
      msgpack.StringValue("readable_roots"),
      string_array(policy.readable_roots),
    ),
    #(
      msgpack.StringValue("scratch"),
      msgpack.StringValue(case policy.scratch {
        ScratchTmpfs -> "tmpfs"
        ScratchPath(path:) -> path
      }),
    ),
    #(msgpack.StringValue("v"), msgpack.IntValue(version)),
    #(
      msgpack.StringValue("writable_roots"),
      string_array(policy.writable_roots),
    ),
  ])
}

/// Encodes the policy to its canonical wire bytes.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(_bytes) =
///   policy.encode(policy.workspace_default("/work"))
/// ```
///
pub fn encode(policy: SandboxPolicy) -> Result(BitArray, msgpack.EncodeError) {
  msgpack.encode(to_msgpack(policy))
}

/// Decodes wire bytes into a policy, totally: any structural problem is
/// a `CorruptionReport`, never a crash. Mirrors the Go helper's strict
/// decoder: unknown keys, missing keys, wrong types, unknown network
/// modes, negative limits, relative paths, a bad scratch, and trailing
/// bytes are all rejected.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(bytes) = policy.encode(policy.workspace_default("/w"))
/// assert policy.decode(bytes) == Ok(policy.workspace_default("/w"))
/// ```
///
pub fn decode(bytes: BitArray) -> Result(SandboxPolicy, CorruptionReport) {
  use value <- result.try(msgpack.decode(bytes))
  from_msgpack(value)
}

/// Decodes an already-parsed msgpack value into a policy, with the same
/// strictness as `decode`. Used when a policy arrives nested inside an
/// `exec_start` body.
pub fn from_msgpack(
  value: MsgPackValue,
) -> Result(SandboxPolicy, CorruptionReport) {
  use entries <- result.try(as_map(value, "policy"))
  use Nil <- result.try(reject_unknown_keys(
    entries,
    [
      "v",
      "writable_roots",
      "readable_roots",
      "protected",
      "network",
      "limits",
      "env_allow",
      "scratch",
      "mounts",
    ],
    "policy",
  ))
  use v <- result.try(required_int(entries, "v", "policy"))

  // Verify policy version matches expected wire version.
  use Nil <- result.try(case v == version {
    True -> Ok(Nil)
    False ->
      Error(fail(
        "policy.v",
        "version " <> int.to_string(version),
        int.to_string(v),
      ))
  })

  use writable_roots <- result.try(required_paths(entries, "writable_roots"))
  use readable_roots <- result.try(required_paths(entries, "readable_roots"))
  use protected <- result.try(required_paths(entries, "protected"))
  use network_value <- result.try(required(entries, "network", "policy"))
  use network <- result.try(network_from_msgpack(network_value))
  use limits_value <- result.try(required(entries, "limits", "policy"))
  use limits <- result.try(limits_from_msgpack(limits_value))
  use env_allow <- result.try(
    required(entries, "env_allow", "policy")
    |> result.try(as_string_array(_, "policy.env_allow")),
  )
  use scratch_text <- result.try(required_string(entries, "scratch", "policy"))

  // Decode scratch configuration from string value.
  use scratch <- result.try(case scratch_text {
    "tmpfs" -> Ok(ScratchTmpfs)
    "/" <> _ -> Ok(ScratchPath(path: scratch_text))
    _ ->
      Error(fail(
        "policy.scratch",
        "\"tmpfs\" or an absolute path",
        scratch_text,
      ))
  })

  use mounts_value <- result.try(required(entries, "mounts", "policy"))
  use mounts <- result.try(mounts_from_msgpack(mounts_value))
  Ok(SandboxPolicy(
    writable_roots:,
    readable_roots:,
    protected:,
    network:,
    limits:,
    env_allow:,
    scratch:,
    mounts:,
  ))
}

/// Encodes a mount structure into MsgPack value.
fn mount_to_msgpack(mount: Mount) -> MsgPackValue {
  msgpack.MapValue([
    #(
      msgpack.StringValue("access"),
      msgpack.StringValue(case mount.access {
        MountReadOnly -> "ro"
        MountReadWrite -> "rw"
      }),
    ),
    #(msgpack.StringValue("path"), msgpack.StringValue(mount.path)),
    #(
      msgpack.StringValue("required"),
      msgpack.BoolValue(case mount.requirement {
        MountRequired -> True
        MountOptional -> False
      }),
    ),
  ])
}

/// Decodes a list of mounts from a MsgPack value.
fn mounts_from_msgpack(
  value: MsgPackValue,
) -> Result(List(Mount), CorruptionReport) {
  case value {
    msgpack.ArrayValue(items:) -> list.try_map(items, mount_from_msgpack)

    // The Go encoder writes a nil slice as msgpack nil, as it does for
    // every other list in this shape.
    msgpack.NilValue -> Ok([])
    other ->
      Error(fail("policy.mounts", "an array of mounts", describe_value(other)))
  }
}

/// Decodes a single mount from a MsgPack map value.
fn mount_from_msgpack(value: MsgPackValue) -> Result(Mount, CorruptionReport) {
  use entries <- result.try(as_map(value, "policy.mounts"))
  use Nil <- result.try(reject_unknown_keys(
    entries,
    ["path", "access", "required"],
    "policy.mounts",
  ))
  use path <- result.try(required_string(entries, "path", "policy.mounts"))

  // Verify mount path is absolute.
  use Nil <- result.try(case string.starts_with(path, "/") {
    True -> Ok(Nil)
    False -> Error(fail("policy.mounts.path", "an absolute path", path))
  })

  use access_text <- result.try(required_string(
    entries,
    "access",
    "policy.mounts",
  ))

  // Decode mount access mode.
  use access <- result.try(case access_text {
    "ro" -> Ok(MountReadOnly)
    "rw" -> Ok(MountReadWrite)
    _ -> Error(fail("policy.mounts.access", "\"ro\" or \"rw\"", access_text))
  })

  use required <- result.try(required_bool(entries, "required", "policy.mounts"))

  // Convert required bool to MountRequirement.
  let requirement = case required {
    True -> MountRequired
    False -> MountOptional
  }

  Ok(Mount(path:, access:, requirement:))
}

/// Encodes network policy to MsgPack value.
fn network_to_msgpack(network: NetworkPolicy) -> MsgPackValue {
  // Each mode is its own map; proxy adds its two host lists and address.
  case network {
    NetworkOff ->
      msgpack.MapValue([
        #(msgpack.StringValue("mode"), msgpack.StringValue("off")),
      ])
    NetworkLoopback ->
      msgpack.MapValue([
        #(msgpack.StringValue("mode"), msgpack.StringValue("loopback")),
      ])
    NetworkFull ->
      msgpack.MapValue([
        #(msgpack.StringValue("mode"), msgpack.StringValue("full")),
      ])
    NetworkProxy(allow:, deny:, proxy:) -> {
      // Map keys stand in alphabetical order, as the module's canonical
      // encoding promises. The deny key is optional and is written only
      // when it says something, so a policy without denies keeps its bytes.
      let deny_entry = case deny {
        [] -> []
        [_, ..] -> [#(msgpack.StringValue("deny"), string_array(deny))]
      }

      msgpack.MapValue(
        list.flatten([
          [#(msgpack.StringValue("allow"), string_array(allow))],
          deny_entry,
          [
            #(msgpack.StringValue("mode"), msgpack.StringValue("proxy")),
            #(msgpack.StringValue("proxy"), msgpack.StringValue(proxy)),
          ],
        ]),
      )
    }
  }
}

/// Decodes network policy from MsgPack value.
fn network_from_msgpack(
  value: MsgPackValue,
) -> Result(NetworkPolicy, CorruptionReport) {
  use entries <- result.try(as_map(value, "policy.network"))
  use mode <- result.try(required_string(entries, "mode", "policy.network"))

  // Decode network policy according to mode variant.
  case mode {
    "off" -> {
      use Nil <- result.try(reject_unknown_keys(
        entries,
        ["mode"],
        "policy.network",
      ))
      Ok(NetworkOff)
    }
    "loopback" -> {
      use Nil <- result.try(reject_unknown_keys(
        entries,
        ["mode"],
        "policy.network",
      ))
      Ok(NetworkLoopback)
    }
    "full" -> {
      use Nil <- result.try(reject_unknown_keys(
        entries,
        ["mode"],
        "policy.network",
      ))
      Ok(NetworkFull)
    }
    "proxy" -> {
      use Nil <- result.try(reject_unknown_keys(
        entries,
        ["mode", "allow", "deny", "proxy"],
        "policy.network",
      ))
      use allow <- result.try(
        required(entries, "allow", "policy.network")
        |> result.try(as_string_array(_, "policy.network.allow")),
      )

      // The deny key is optional: a policy encoded before it existed
      // carries none, and the Go encoder writes an empty list as nil, so
      // both read as the empty list.
      use deny <- result.try(case find(entries, "deny") {
        Error(Nil) -> Ok([])
        Ok(value) -> as_string_array(value, "policy.network.deny")
      })

      use proxy <- result.try(required_string(
        entries,
        "proxy",
        "policy.network",
      ))
      Ok(NetworkProxy(allow:, deny:, proxy:))
    }
    _ ->
      Error(fail("policy.network.mode", "off, loopback, proxy, or full", mode))
  }
}

/// Encodes limits structure to MsgPack value.
fn limits_to_msgpack(limits: Limits) -> MsgPackValue {
  msgpack.MapValue([
    #(msgpack.StringValue("cpu_s"), msgpack.IntValue(limits.cpu_s)),
    #(msgpack.StringValue("fsize_bytes"), msgpack.IntValue(limits.fsize_bytes)),
    #(msgpack.StringValue("mem_bytes"), msgpack.IntValue(limits.mem_bytes)),
    #(
      msgpack.StringValue("output_bytes"),
      msgpack.IntValue(limits.output_bytes),
    ),
    #(msgpack.StringValue("pids"), msgpack.IntValue(limits.pids)),
    #(msgpack.StringValue("wall_s"), msgpack.IntValue(limits.wall_s)),
  ])
}

/// Decodes limits structure from MsgPack value.
fn limits_from_msgpack(
  value: MsgPackValue,
) -> Result(Limits, CorruptionReport) {
  use entries <- result.try(as_map(value, "policy.limits"))
  use Nil <- result.try(reject_unknown_keys(
    entries,
    ["cpu_s", "wall_s", "mem_bytes", "pids", "fsize_bytes", "output_bytes"],
    "policy.limits",
  ))
  use cpu_s <- result.try(required_limit(entries, "cpu_s"))
  use wall_s <- result.try(required_limit(entries, "wall_s"))
  use mem_bytes <- result.try(required_limit(entries, "mem_bytes"))
  use pids <- result.try(required_limit(entries, "pids"))
  use fsize_bytes <- result.try(required_limit(entries, "fsize_bytes"))
  use output_bytes <- result.try(required_limit(entries, "output_bytes"))
  Ok(Limits(cpu_s:, wall_s:, mem_bytes:, pids:, fsize_bytes:, output_bytes:))
}

// --- decoding plumbing --------------------------------------------------

/// Constructs a corruption report for policy decoding errors.
fn fail(
  subject: String,
  expected: String,
  context: String,
) -> CorruptionReport {
  corruption.report(
    at: "broker/policy.decode",
    on: subject,
    expected:,
    context:,
  )
}

fn string_array(items: List(String)) -> MsgPackValue {
  msgpack.ArrayValue(list.map(items, msgpack.StringValue))
}

/// Decodes a MsgPack value as a map entries list.
fn as_map(
  value: MsgPackValue,
  subject: String,
) -> Result(List(#(MsgPackValue, MsgPackValue)), CorruptionReport) {
  case value {
    msgpack.MapValue(entries:) -> Ok(entries)
    _ -> Error(fail(subject, "a msgpack map", describe_value(value)))
  }
}

/// Rejects any map keys not in the known keys list.
fn reject_unknown_keys(
  entries: List(#(MsgPackValue, MsgPackValue)),
  known: List(String),
  subject: String,
) -> Result(Nil, CorruptionReport) {
  list.try_each(entries, fn(entry) {
    case entry.0 {
      msgpack.StringValue(key) ->
        case list.contains(known, key) {
          True -> Ok(Nil)
          False -> Error(fail(subject, "no unknown keys", key))
        }
      other -> Error(fail(subject, "string keys", describe_value(other)))
    }
  })
}

/// Finds a key in a MsgPack map entries list.
fn find(
  entries: List(#(MsgPackValue, MsgPackValue)),
  key: String,
) -> Result(MsgPackValue, Nil) {
  list.find_map(entries, fn(entry) {
    case entry.0 == msgpack.StringValue(key) {
      True -> Ok(entry.1)
      False -> Error(Nil)
    }
  })
}

/// Extracts a required key from a MsgPack map entries list.
fn required(
  entries: List(#(MsgPackValue, MsgPackValue)),
  key: String,
  subject: String,
) -> Result(MsgPackValue, CorruptionReport) {
  // map_error, not replace_error: the reason is a string concatenation
  // built on every key of every decode, taken or not (house rule R1).
  find(entries, key)
  |> result.map_error(fn(_) { fail(subject, "required key " <> key, "missing") })
}

/// Extracts a required integer key from map entries.
fn required_int(
  entries: List(#(MsgPackValue, MsgPackValue)),
  key: String,
  subject: String,
) -> Result(Int, CorruptionReport) {
  use value <- result.try(required(entries, key, subject))

  // Verify value is an integer.
  case value {
    msgpack.IntValue(number) -> Ok(number)
    other ->
      Error(fail(subject <> "." <> key, "an integer", describe_value(other)))
  }
}

/// Extracts a non-negative integer limit from map entries.
fn required_limit(
  entries: List(#(MsgPackValue, MsgPackValue)),
  key: String,
) -> Result(Int, CorruptionReport) {
  use number <- result.try(required_int(entries, key, "policy.limits"))

  // Verify limit integer is non-negative.
  case number < 0 {
    True ->
      Error(fail(
        "policy.limits." <> key,
        "a non-negative integer",
        int.to_string(number),
      ))
    False -> Ok(number)
  }
}

/// Extracts a required string key from map entries.
fn required_string(
  entries: List(#(MsgPackValue, MsgPackValue)),
  key: String,
  subject: String,
) -> Result(String, CorruptionReport) {
  use value <- result.try(required(entries, key, subject))

  // Verify value is a string.
  case value {
    msgpack.StringValue(text) -> Ok(text)
    other ->
      Error(fail(subject <> "." <> key, "a string", describe_value(other)))
  }
}

/// Extracts a required boolean key from map entries.
fn required_bool(
  entries: List(#(MsgPackValue, MsgPackValue)),
  key: String,
  subject: String,
) -> Result(Bool, CorruptionReport) {
  use value <- result.try(required(entries, key, subject))

  // Verify value is a boolean.
  case value {
    msgpack.BoolValue(flag) -> Ok(flag)
    other -> Error(fail(subject <> "." <> key, "a bool", describe_value(other)))
  }
}

/// Extracts an array of absolute path strings from map entries.
fn required_paths(
  entries: List(#(MsgPackValue, MsgPackValue)),
  key: String,
) -> Result(List(String), CorruptionReport) {
  use value <- result.try(required(entries, key, "policy"))
  use paths <- result.try(as_string_array(value, "policy." <> key))
  use Nil <- result.try(
    list.try_each(paths, fn(path) {
      case string.starts_with(path, "/") {
        True -> Ok(Nil)
        False -> Error(fail("policy." <> key, "absolute paths", path))
      }
    }),
  )
  Ok(paths)
}

/// Decodes a MsgPack value into a string array.
fn as_string_array(
  value: MsgPackValue,
  subject: String,
) -> Result(List(String), CorruptionReport) {
  case value {
    msgpack.ArrayValue(items:) ->
      list.try_map(items, fn(item) {
        case item {
          msgpack.StringValue(text) -> Ok(text)
          other ->
            Error(fail(subject, "string elements", describe_value(other)))
        }
      })

    // The Go encoder writes a nil slice as msgpack nil; accept it as
    // the empty list when decoding (we never emit it ourselves).
    msgpack.NilValue -> Ok([])
    other -> Error(fail(subject, "an array of strings", describe_value(other)))
  }
}

/// Returns a human-readable description of a MsgPack value type.
fn describe_value(value: MsgPackValue) -> String {
  case value {
    msgpack.NilValue -> "nil"
    msgpack.BoolValue(_) -> "a bool"
    msgpack.IntValue(number) -> "int " <> int.to_string(number)
    msgpack.FloatValue(_) -> "a float"
    msgpack.StringValue(text) -> "string \"" <> text <> "\""
    msgpack.BinaryValue(_) -> "a binary"
    msgpack.ArrayValue(_) -> "an array"
    msgpack.MapValue(_) -> "a map"
  }
}
