//// The production `compile.Builder` — `gleam build`, run hermetically
//// inside a network-off jail against a pre-seeded package cache.
////
//// The compile service prepares a build root (the program under its pinned
//// module name, the generated satellite entry, and a `gleam.toml` that
//// pins exactly the prelude and one standard-library version) and then
//// hands that root to a `Builder`. This is the one that runs for real.
////
//// # What makes the build hermetic
////
//// Three things, in order of how much they matter:
////
//// 1. **The network is off, by policy, in the kernel.** The build is an
////    ordinary `broker.clear_call` whose requirements set `NetworkOff`,
////    dispatched with `RefuseNarrowed`, so a session base that cannot
////    deliver a network-off jail refuses the build instead of running it
////    open. The Go helper enforces that at socket creation (seccomp) and
////    with an interface-less network namespace (bwrap) — two layers,
////    either sufficient.
//// 2. **The packages are already there.** Gleam re-resolves — and reaches
////    Hex — whenever a project root has no `build/packages`, so the build
////    root is prepared as a copy of a seed that was resolved once, online
////    (`codemode/seed`). The builder refuses to run against a seed whose
////    dependency table is not byte-identical to the one the compile
////    service generated.
//// 3. **Nothing outside the build root is needed.** The prelude is
////    vendored *inside* it, so the composed policy grants exactly one
////    writable root — the build root — plus read access to the toolchain.
////
//// The clone is also where the generated `cap/mcp/<server>` façades are
//// installed, and the ordering is not incidental: cloning the seed
//// replaces `vendor/` wholesale, so a module written before it would be
//// deleted, and a module written after it is part of the `cap` package
//// the program imports from — which is what lets a façade reach the
//// internal marshaling seam at all. Only the modules the vetted program
//// imports arrive here (`codemode.execute` filters), and none of it
//// touches the dependency table `seed.verify` compares.
////
//// A build that nonetheless tries to resolve is diagnosed as such rather
//// than reported as a broken program: the seed is what failed, not the
//// model's source.
////
//// # `--warnings-as-errors`, and what it buys
////
//// The build runs with warnings as errors. That is a security choice, not
//// a tidiness one: Gleam warns (and does not yet error) when a module from
//// a *transitive* dependency is imported, and `gleam/erlang/process`,
//// `gleam/otp/*`, and `core/*` are exactly that in a generated program.
//// With warnings as errors, importing one is a compile error — so the
//// build graph is closed to them by the compiler and not only by the
//// vetting allowlist (M4 triage CH-F1).
////
//// The price is that ordinary warnings — an unused variable, an unused
//// import — also fail the build. That is acceptable, and arguably right:
//// the failure is a structured `BuildRejected` carrying the compiler's own
//// diagnostics, which is precisely what the model reads and fixes, and the
//// type checker is already doing double duty as the tool-argument
//// validator here. One failure is not left to the model: when every
//// diagnostic is an unused import, argument or variable warning,
//// `codemode.execute` repairs them and builds once more
//// (`codemode/unused_repair`), so this builder never learns of it and the
//// flag is unchanged.
////
//// # `PATH`, `TMPDIR` and `HOME` are required
////
//// `gleam build` shells out to `erl` and `rebar3` (when compiling native
//// packages such as `esqlite_loom`), so the jailed build needs `PATH` in its
//// environment and in the composed policy's `env_allow`. Without `PATH` the
//// compiler dies with an escript error that looks nothing like a missing
//// environment variable, and without `HOME` OTP leaves `init:get_argument(home)`
//// unset and `rebar_dir:home_dir/0` crashes with `{badmatch, error}`. Both
//// requirements are stated here and checked by the composition.
////
//// The jail replaces `/tmp` with its scratch tmpfs, which is not writable
//// by a network-off build, and the host's `$HOME` sits outside the build's
//// writable root. The compile service prepares `build_root/tmp` and
//// `build_root/home`, and this builder pins `TMPDIR` and `HOME` to them rather
//// than inheriting host paths the build cannot reach or write.

import broker/broker.{type Broker, type CallSpec}
import broker/exec.{type EnforcementDemand, type ExecResult}
import broker/policy.{type SandboxPolicy}
import codemode/compile.{
  type BuildProducts, type Built, type CompileError, type Dependency, Built,
}
import codemode/enforcement
import codemode/identity.{type PhaseIdentity}
import codemode/internal/ffi_build
import codemode/seed
import filepath
import gleam/bit_array
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/result
import gleam/string
import simplifile
import tools/blob
import tools/tool.{type Collected}

/// The directory, inside a build root, the flattened `.beam` set is
/// gathered into. One directory means one `-pa` on the satellite's argv.
pub const beam_directory = "ebin"

// How long the synchronous clearance for the build may take.
const clear_timeout_ms = 5000

// Slack over the build timeout before the collector gives up on a helper
// that never settles.
const settle_margin_ms = 10_000

// How much compiler output to carry back as diagnostics.
const diagnostics_limit = 8000

const tmp_env = "TMPDIR"

const home_env = "HOME"

/// Everything the production builder needs beyond the build phase's
/// identity and the build root.
///
/// Deliberately carries no operation, step or budget: those reach the
/// build as the `PhaseIdentity` the pipeline derived from the execution's
/// one `ExecIdentity`, so a caller cannot configure the build to clear
/// under coordinates of its own (`codemode/identity`). The one thing
/// that does arrive carrying the call's coordinates is `observe`, and it
/// reaches no clearance: the closure keys the output it publishes for a
/// display, nothing more.
pub type BuildConfig {
  BuildConfig(
    /// The running broker the build is dispatched through.
    broker: Broker,
    /// The prepared seed (`codemode/seed`) the build root is cloned from.
    seed_root: String,
    /// Absolute path to the `gleam` executable.
    gleam_path: String,
    /// The session base policy. The builder adds its harness-owned `TMPDIR`
    /// name to the derived call base; callers need not authorize it.
    base_policy: SandboxPolicy,
    /// Roots the build may read: the Gleam and Erlang toolchains.
    /// Usually the session base's own `readable_roots`, since the base
    /// is what names the toolchain regions and a requirement the base
    /// does not cover is a narrowing rather than a grant.
    toolchain_roots: List(String),
    /// Enforcement strictness demanded of the jailed build.
    demand: EnforcementDemand,
    /// The child environment. Must carry `PATH`; `TMPDIR` is pinned by the
    /// builder to the prepared directory inside the build root.
    env: List(#(String, String)),
    /// The dependency table the compile service pins, checked against the
    /// seed's.
    dependencies: List(Dependency),
    /// How long the build itself may take.
    timeout_ms: Int,
    /// Who is shown the build's rolling output tail after every chunk
    /// (`tools/tool.collect_observed`). A compile is the longest jailed
    /// stage a terminal waits on with nothing else to draw, so the
    /// `code_mode` tool passes its `Ctx.observe_output` here and the
    /// compiler's own lines reach the screen while it runs;
    /// `tool.ignore_output()` for a build nobody is watching.
    observe: fn(tool.OutputTail) -> Nil,
  )
}

/// Builds the production `compile.Builder`. The identity and the
/// generated modules arrive per build, from the pipeline; the
/// configuration holds neither.
pub fn builder(config: BuildConfig) -> compile.Builder {
  fn(phase, build_root, generated) {
    build(config, phase, build_root, generated)
  }
}

/// Prepares hermetic workspace and runs the sandboxed compiler build.
///
/// The build's report is a return value, not a callback: a caller holding
/// the products holds what the kernel enforced on the jail that made them,
/// and a build that never ran says so rather than saying nothing
/// (`codemode/enforcement`, issue #5).
fn build(
  config: BuildConfig,
  phase: PhaseIdentity,
  root: String,
  generated: List(#(String, String)),
) -> Built {
  case ffi_build.measure("prepare", fn() { prepare(config, root, generated) }) {
    Error(error) ->
      Built(
        result: Error(error),
        enforcement: enforcement.Unreported(
          "it was never dispatched: its seed could not be prepared",
        ),
      )
    Ok(Nil) -> run_build(config, phase, root)
  }
}

/// Verifies the seed directory, clones its contents into the build root, and writes generated facades.
fn prepare(
  config: BuildConfig,
  root: String,
  generated: List(#(String, String)),
) -> Result(Nil, CompileError) {
  use _ <- result.try(
    seed.verify(config.seed_root, config.dependencies)
    |> result.map_error(compile.BuildUnavailable),
  )
  use _ <- result.try(clone_seed(config.seed_root, root))
  install_generated(root, generated)
}

/// Writes generated MCP facade modules into the vendored cap tree.
///
/// The generated `cap/mcp/<server>` façades, written into the vendored
/// prelude *after* the clone and before the compiler runs.
///
/// The order is the whole of it. `clone_seed` deletes `vendor/` and copies
/// the seed's over it, so anything written there earlier — by the compile
/// service, by a previous execution — is gone by the time the build
/// starts. Writing here is what makes the modules part of the `cap`
/// package the program imports from, which is what lets a façade reach
/// `cap/internal/mcp` at all.
///
/// The seed's dependency table is untouched, so `seed.verify` above still
/// holds: what changes is one package's *sources*, which Gleam recompiles
/// from the seeded cache without resolving anything.
fn install_generated(
  root: String,
  generated: List(#(String, String)),
) -> Result(Nil, CompileError) {
  list.try_each(generated, fn(module) {
    let path = compile.generated_path(root, module.0)
    use _ <- result.try(
      simplifile.create_directory_all(filepath.directory_name(path))
      |> file_error("create the directory for " <> module.0),
    )
    simplifile.write(to: path, contents: module.1)
    |> file_error("write " <> module.0)
  })
}

// --- preparing the root ---------------------------------------------------

/// The child of a seed's `build` directory that holds the dependencies'
/// own sources. Everything else under `build` holds artifacts derived
/// from them.
pub const package_sources = "packages"

/// Orders the children of a seed's `build` directory for cloning, so that
/// the dependencies' sources are written before anything derived from
/// them.
///
/// This exists because of the one freshness question in a Gleam build
/// with no content hash behind it. A dependency's native `.erl` files are
/// copied forward from `build/packages/<pkg>/src` into
/// `build/dev/erlang/<pkg>`, and the compiler skips that copy — and the
/// `erlc` run behind it — only while the source is no newer than the
/// destination. Gleam modules are not exposed to this: their mtimes are a
/// cheap gate in front of a source fingerprint, which decides.
///
/// A directory copy does not carry mtimes across, so both trees are
/// stamped with the time they were written, and whichever is written
/// second reads as the newer one. Cloning `build` wholesale leaves that
/// to directory traversal order, which is a property of the filesystem
/// rather than of this program. Naming the order here removes the
/// question instead of answering it per host.
///
/// ## Examples
///
/// ```gleam
/// assert build.clone_order(["dev", "packages"]) == ["packages", "dev"]
/// ```
///
pub fn clone_order(entries: List(String)) -> List(String) {
  let #(sources, derived) =
    list.partition(entries, fn(entry) { entry == package_sources })

  list.append(sources, derived)
}

/// Copies vendored prelude, manifest, and cached packages from the seed directory.
///
/// Clones the seed's vendored prelude, resolved manifest, and package cache
/// into the build root the compile service already wrote sources into. The
/// seed's own compiled program is dropped: an artifact from the placeholder
/// has no business being in the set this build produces.
///
/// Anything a previous build left in the root goes first. The build root is
/// meant to be fresh, but "meant to be" is not a guarantee, and a stale
/// `ebin` would silently join the artifact — and its content address.
///
/// The sequence below is the ordering `clone_order` explains, and it runs
/// wider than that one directory: `vendor` holds the path dependencies'
/// sources, including `cap`'s own native `.erl`, so it too must land
/// before `build/dev` receives the copies made from it. Written this way,
/// no dependency is ever recompiled in a build root, and the compiled
/// bytes the address is taken over are the seed's own.
fn clone_seed(seed_root: String, root: String) -> Result(Nil, CompileError) {
  use _ <- result.try(
    simplifile.delete_all([
      root <> "/vendor",
      root <> "/build",
      root <> "/manifest.toml",
      root <> "/" <> beam_directory,
    ])
    |> file_error("clear previous seed"),
  )
  use _ <- result.try(copy_tree(seed_root <> "/vendor", root <> "/vendor"))
  use _ <- result.try(copy_file(
    seed_root <> "/manifest.toml",
    root <> "/manifest.toml",
  ))
  use _ <- result.try(clone_build(seed_root <> "/build", root <> "/build"))
  simplifile.delete_all([root <> "/build/dev/erlang/" <> compile.package_name])
  |> file_error("drop placeholder program")
}

/// Copies the build directory contents in the deterministic clone order.
///
/// Copies the seed's `build` directory one child at a time, in the order
/// `clone_order` gives, rather than as a single tree.
///
/// The children are a mixture: `packages` and `dev` are directories, the
/// per-target lock files beside them are ordinary files, so each is
/// dispatched on what it is. A child the seed does not have cannot appear
/// here, since the list is read from the seed itself.
fn clone_build(
  source: String,
  destination: String,
) -> Result(Nil, CompileError) {
  use entries <- result.try(
    simplifile.read_directory(source) |> file_error("read " <> source),
  )
  use _ <- result.try(
    simplifile.create_directory_all(destination)
    |> file_error("create " <> destination),
  )

  list.try_each(clone_order(entries), fn(entry) {
    clone_child(source <> "/" <> entry, destination <> "/" <> entry)
  })
}

/// Recursively copies a directory or copies a file during seed replication.
fn clone_child(
  source: String,
  destination: String,
) -> Result(Nil, CompileError) {
  case simplifile.is_directory(source) {
    Ok(True) -> copy_tree(source, destination)
    Ok(False) | Error(_) -> copy_file(source, destination)
  }
}

// --- running the build ----------------------------------------------------

/// Requests build clearance from the broker and awaits compiler output.
fn run_build(config: BuildConfig, phase: PhaseIdentity, root: String) -> Built {
  let events = process.new_subject()

  // Clear the hermetic build execution call with the broker.
  case
    broker.clear_call(
      config.broker,
      build_call(config, phase, root),
      events:,
      waiting: clear_timeout_ms,
    )
  {
    Error(refusal) -> build_refused(refusal)
    Ok(_handle) -> collect_build(config, root, events)
  }
}

/// Wraps broker clearance refusal into an unexecuted build result.
fn build_refused(refusal: broker.Refusal) -> Built {
  Built(
    result: Error(compile.BuildUnavailable(
      "the hermetic build was refused: " <> refusal_text(refusal),
    )),
    enforcement: enforcement.Unreported("it was refused before it ran"),
  )
}

/// Collects call events and exit status from a running sandboxed build.
fn collect_build(
  config: BuildConfig,
  root: String,
  events: Subject(broker.CallEvent),
) -> Built {
  case
    ffi_build.measure("compile", fn() {
      tool.collect_observed(
        events,
        waiting: config.timeout_ms + settle_margin_ms,
        observe: config.observe,
      )
    })
  {
    Error(Nil) -> build_unsettled()
    Ok(collected) ->
      Built(
        result: result.try(settle(collected), fn(_nil) {
          ffi_build.measure("products", fn() { products(root) })
        }),
        enforcement: enforcement.of_call(collected.outcome),
      )
  }
}

/// Constructs a build failure result for a process that never settled.
fn build_unsettled() -> Built {
  Built(
    result: Error(compile.BuildUnavailable(
      "the hermetic build produced no settlement",
    )),
    enforcement: enforcement.Unreported(
      "it produced no settlement, so its helper never reported",
    ),
  )
}

/// Checks execution exit code and returns compilation error diagnostics.
fn settle(collected: Collected) -> Result(Nil, CompileError) {
  case collected.outcome {
    broker.CallFailed(failure:) ->
      Error(compile.BuildUnavailable(
        "the hermetic build could not run: " <> tool.exec_failure_text(failure),
      ))
    broker.CallExited(result:) -> settle_exit(result, diagnostics(collected))
  }
}

/// Inspects process exit code and timeout status to classify build outcome.
fn settle_exit(
  result: ExecResult,
  diagnostics: String,
) -> Result(Nil, CompileError) {
  case result.timed_out, result.code {
    True, _ ->
      Error(compile.BuildUnavailable(
        "the hermetic build hit its wall limit and was killed",
      ))
    False, 0 -> Ok(Nil)

    // A build that reached for Hex is a broken *seed*, not a broken
    // program, and saying so is the difference between "fix your code"
    // and "rebuild the package cache".
    False, _ -> diagnose_failure(diagnostics)
  }
}

/// Distinguishes offline seed resolution attempts from program compilation errors.
fn diagnose_failure(diagnostics: String) -> Result(Nil, CompileError) {
  case reached_for_hex(diagnostics) {
    True ->
      Error(compile.BuildUnavailable(
        "the hermetic build tried to resolve dependencies, which means its "
        <> "package cache was not usable; the network was off, so it failed "
        <> "rather than fetching: "
        <> diagnostics,
      ))
    False -> Error(compile.BuildRejected(diagnostics:))
  }
}

// Gleam announces resolution before it happens and names the Hex repo when
// it fails, so either marker identifies a build that left the seed behind.
fn reached_for_hex(diagnostics: String) -> Bool {
  string.contains(diagnostics, "Resolving versions")
  || string.contains(diagnostics, "hex.pm")
}

/// The clearance that runs the build: network off, exactly one writable
/// root (the build root), and the toolchain readable.
///
/// The `{op_id, step_id}` and the budget come from `identity` and from
/// nowhere else, so this clearance lands in whichever ledger the
/// execution's `BuildLedger` chose — the execution's own, or its `-build`
/// sub-step — and never in a third.
///
/// The grants come from the same place, and for a build phase they are
/// empty by construction: `identity.build_phase` drops the execution's
/// approval rather than forwarding it, so an approved escalation never
/// widens the hermetic build. That matters more here than anywhere else
/// in the pipeline, because `policy.compose` applies grants *after* the
/// meet — a `GrantNetwork` reaching this call would undo the one property
/// the build exists to have. See `codemode/identity`, "The widening, and
/// why it lives here".
pub fn build_call(
  config: BuildConfig,
  phase: PhaseIdentity,
  root: String,
) -> CallSpec {
  broker.CallSpec(
    op_id: identity.op_id(phase),
    step_id: identity.step_id(phase),
    base_policy: build_base_policy(config),
    requirements: build_requirements(config, root),
    grants: identity.grants(phase),
    // Nothing about a hermetic build is best-effort: a session base that
    // cannot deliver these requirements must refuse, not run a build with
    // the network on or the workspace writable.
    response: broker.RefuseNarrowed,
    demand: config.demand,
    argv: [config.gleam_path, "build", "--warnings-as-errors"],
    env: build_env(config, root),
    cwd: root,
    budget: identity.pooled_budget(phase),
  )
}

/// What the build requires of the session base. Narrower than the base in
/// every dimension it touches: one writable root, the toolchain readable,
/// the network off, and only the environment names actually passed.
pub fn build_requirements(config: BuildConfig, root: String) -> SandboxPolicy {
  let env = build_env(config, root)
  policy.SandboxPolicy(
    ..config.base_policy,
    writable_roots: [root],
    readable_roots: list.unique([root, ..config.toolchain_roots]),
    network: policy.NetworkOff,
    env_allow: list.map(env, fn(pair) { pair.0 }),
  )
}

/// Both `TMPDIR` and `HOME` sit inside the prepared build root, the one writable
/// root the jail admits. Pinning them here prevents a caller's environment from
/// shadowing either with a host path and ensures `rebar3` finds a valid home.
fn build_env(config: BuildConfig, root: String) -> List(#(String, String)) {
  let permitted =
    list.filter(config.env, fn(pair) { pair.0 != tmp_env && pair.0 != home_env })
  [#(tmp_env, root <> "/tmp"), #(home_env, root <> "/home"), ..permitted]
}

/// `TMPDIR` and `HOME` are minted by this builder and point beneath its one
/// writable root. Authorizing both names on the derived call base lets them
/// survive the policy meet without widening the session base or run phase.
fn build_base_policy(config: BuildConfig) -> SandboxPolicy {
  policy.SandboxPolicy(
    ..config.base_policy,
    env_allow: list.unique(
      list.append(config.base_policy.env_allow, [tmp_env, home_env]),
    ),
  )
}

// --- the products ---------------------------------------------------------

/// Flattens compiled beam modules from packages into a single directory.
///
/// Flattens every package's compiled modules into one directory and hashes
/// the result. Flattening is safe because Gleam prefixes a module's beam
/// name with its package (`gleam@list`, `cap@fs`), so no two packages can
/// collide; and one directory is one `-pa` for the satellite's argv.
fn products(root: String) -> Result(BuildProducts, CompileError) {
  let beam_dir = root <> "/" <> beam_directory
  let erlang_root = root <> "/build/dev/erlang"
  use _ <- result.try(
    simplifile.create_directory_all(beam_dir)
    |> file_error("create " <> beam_dir),
  )
  use packages <- result.try(
    simplifile.read_directory(erlang_root)
    |> file_error("read " <> erlang_root),
  )
  use gathered <- result.try(
    list.try_fold(list.sort(packages, string.compare), [], fn(acc, package) {
      let package_root = erlang_root <> "/" <> package
      use modules <- result.try(gather(package_root <> "/ebin", beam_dir, acc))

      // The trusted SQLite dependency owns the only native library this
      // artifact admits. Keeping it beside its module preserves the same
      // readable root and lets the loader avoid the program's working directory.
      use _ <- result.try(gather_sqlite(package, package_root, beam_dir))
      Ok(modules)
    }),
  )
  let entry = compile.entry_module <> ".beam"

  // Ensure entry module was generated and compute overall manifest digest.
  case list.contains(gathered, entry) {
    False ->
      Error(compile.ArtifactIncomplete(
        "the build produced no " <> entry <> " in " <> beam_dir,
      ))
    True -> {
      use manifest_hash <- result.try(fingerprint_directory(beam_dir))
      Ok(compile.BuildProducts(beam_dir:, manifest_hash:))
    }
  }
}

/// Copies the trusted SQLite native NIF shared object into the destination directory.
///
/// Rebar names the OTP application `esqlite`, while a local Gleam package
/// uses its Hex name. Both layouts carry the same fixed library; arbitrary
/// priv files never enter a program's artifact through this boundary.
fn gather_sqlite(
  package: String,
  package_root: String,
  destination: String,
) -> Result(Nil, CompileError) {
  case package {
    "esqlite" | "esqlite_loom" ->
      simplifile.copy_file(
        at: package_root <> "/priv/" <> sqlite_library,
        to: destination <> "/" <> sqlite_library,
      )
      |> file_error("copy the trusted SQLite native library")
      |> result.replace(Nil)
    _other_package -> Ok(Nil)
  }
}

const sqlite_library = "esqlite3_nif.so"

/// Transfers the private compiler outputs directly into the artifact.
///
/// Moves one package's `ebin` into the flattened directory, returning the
/// names taken so far. A package directory without an `ebin` (Gleam keeps
/// bookkeeping directories alongside the real ones) contributes nothing.
fn gather(
  ebin: String,
  destination: String,
  taken: List(String),
) -> Result(List(String), CompileError) {
  // Read ebin directory entries if present.
  case simplifile.read_directory(ebin) {
    Error(_) -> Ok(taken)
    Ok(entries) ->
      list.try_fold(entries, taken, fn(acc, name) {
        // Only compiled modules belong on the satellite load path.
        case compiled_module(name) {
          False -> Ok(acc)
          True -> {
            let source = ebin <> "/" <> name
            use info <- result.try(
              simplifile.link_info(source) |> file_error("inspect " <> name),
            )

            // The compiler has exited and no later stage reads this private
            // cache. Reuse its files, but never move a link into the load path.
            use _ <- result.try(case simplifile.file_info_type(info) {
              simplifile.File ->
                simplifile.rename(source, destination <> "/" <> name)
                |> file_error("move " <> name)
              _other ->
                Error(compile.WorkspaceSetupFailed(
                  "expected regular module " <> name,
                ))
            })

            Ok([name, ..acc])
          }
        }
      })
  }
}

/// A content address over a whole compiled set: every file's name and the
/// hash of its bytes, sorted, hashed again. One changed byte anywhere in
/// the artifact changes it.
///
/// The address is a function of three things and no others: the seed's
/// compiled bytes, which arrive here by copy and are never recompiled
/// (`clone_order`); the program's source, which is what the build
/// actually compiles; and the path of the build root it was compiled in,
/// because `erlc` records the absolute source path of each module it
/// compiles in three of the module's chunks. The last of those is why two
/// builds must share a build root to share an address, and why they then
/// do so reliably — a dependency that recompiled would drag the same path
/// into its own chunks, and which dependencies recompiled was once a
/// property of the host's directory traversal order.
///
/// Public and reading the directory itself, because the address has to be
/// recomputable *later*, over a copy, by something that never saw the
/// build. That is what lets an extension install record its artifact's
/// address and every later load check the beam set on disk against it —
/// and it is the same function over the same directory in both places, so
/// the two cannot drift into disagreeing about what the address is.
///
/// Only `.beam`, `.app`, and the fixed `esqlite3_nif.so` library count.
/// SQLite's executable bytes belong to the same address as the module that
/// loads them. Other files dropped into the directory are outside the
/// artifact's admitted set and do not change its address.
///
/// ## Examples
///
/// ```gleam
/// // build.fingerprint_directory(artifact.beam_dir) == artifact.manifest_hash
/// ```
///
pub fn fingerprint_directory(beam_dir: String) -> Result(String, CompileError) {
  use entries <- result.try(
    simplifile.read_directory(beam_dir) |> file_error("read " <> beam_dir),
  )
  fingerprint(beam_dir, list.filter(entries, artifact_file))
}

fn artifact_file(name: String) -> Bool {
  compiled_module(name) || name == sqlite_library
}

fn compiled_module(name: String) -> Bool {
  string.ends_with(name, ".beam") || string.ends_with(name, ".app")
}

/// Computes deterministic content digest over sorted artifact file hashes.
fn fingerprint(
  beam_dir: String,
  names: List(String),
) -> Result(String, CompileError) {
  use lines <- result.try(
    list.try_map(list.sort(names, string.compare), fn(name) {
      use bytes <- result.try(
        simplifile.read_bits(from: beam_dir <> "/" <> name)
        |> file_error("read " <> name),
      )
      Ok(name <> " " <> blob.ref_for(bytes))
    }),
  )
  Ok(blob.ref_for(bit_array.from_string(string.join(lines, "\n"))))
}

// --- helpers --------------------------------------------------------------

/// Requests a private copy while keeping the portable path for other hosts.
fn copy_tree(source: String, destination: String) -> Result(Nil, CompileError) {
  ffi_build.clone_tree(source, destination, fn() {
    simplifile.copy_directory(at: source, to: destination)
    |> result.map_error(simplifile.describe_error)
  })
  |> result.map_error(fn(reason) {
    compile.WorkspaceSetupFailed("could not clone " <> source <> ": " <> reason)
  })
}

fn copy_file(source: String, destination: String) -> Result(Nil, CompileError) {
  simplifile.copy_file(at: source, to: destination)
  |> file_error("copy " <> source)
  |> result.replace(Nil)
}

/// Maps simplifile errors to WorkspaceSetupFailed compile errors.
fn file_error(
  outcome: Result(a, simplifile.FileError),
  what: String,
) -> Result(a, CompileError) {
  result.map_error(outcome, fn(error) {
    compile.WorkspaceSetupFailed(
      "could not " <> what <> ": " <> simplifile.describe_error(error),
    )
  })
}

fn diagnostics(collected: Collected) -> String {
  let text =
    string.trim(text_of(collected.stdout) <> "\n" <> text_of(collected.stderr))
  string.slice(text, at_index: 0, length: diagnostics_limit)
}

fn text_of(bytes: BitArray) -> String {
  case bit_array.to_string(bytes) {
    Ok(text) -> text
    Error(Nil) -> ""
  }
}

/// Formats a broker clearance refusal into diagnostic description text.
fn refusal_text(refusal: broker.Refusal) -> String {
  case refusal {
    broker.PolicyRefused(denial:) -> "policy refused: " <> denial.reason
    broker.InvalidPolicy(error: _) -> "the composed policy is invalid"
    broker.BudgetRefused(refusal: _) -> "the pooled budget refused it"
    broker.MintRefused(error: _) -> "the broker could not mint a token"
    broker.NoHelper(error: _) -> "no sandbox helper was available"
    broker.OperationAborted -> "the operation was aborted"
    broker.BrokerUnavailable -> "the tool broker is unavailable"
  }
}
