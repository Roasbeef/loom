//// The code-mode end-to-end acceptance: a real model-written program goes
//// through vetting, a real hermetic `gleam build` inside a network-off
//// jail, and a real jailed `erl` satellite that makes a real capability
//// call back through the broker over a real AF_UNIX socket — and the
//// structured `Outcome` that comes back carries what the jailed command
//// actually printed.
////
//// Feature-detected. When the Go toolchain, the Gleam/Erlang toolchain, or
//// the prepared build seed is missing, each test prints a skip reason and
//// passes, so `make check` stays hermetic and fast. `make e2e-codemode`
//// builds the helper and the seed first, so there it really runs.
////
//// # Degraded-mode honesty
////
//// The claims this suite can prove depend on what the kernel provides.
//// Every run prints the helper's own enforcement report for both the build
//// and the satellite, and says in as many words whether network-off was
//// *enforced* — the hermeticity claim rests entirely on that, and a run on
//// a kernel without seccomp proves the build works offline, not that it
//// could not have reached the network. `make selftest` reports the same
//// facts for the layers this suite does not exercise directly.

import broker/budget
import broker/exec
import broker/policy
import broker/token
import codemode/build
import codemode/codemode
import codemode/compile
import codemode/enforcement
import codemode/identity
import codemode/launch
import codemode/satellite
import codemode/vet
import codemode/vet/policy as vet_policy
import core/clock
import core/ids
import core/msgpack
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/option
import gleam/string
import simplifile
import support/rig.{type Prerequisites, type Rig}
import tools/call_record
import tools/codemode_recipes
import tools/tool

// What the jailed `/bin/echo` prints, and therefore what the program's
// structured outcome must carry back through three trust boundaries.
const echoed = "loom-code-mode"

const expected_outcome = "echo=loom-code-mode exit=0"

/// A program that vets, compiles, and makes one genuine capability call,
/// after one the default router does not serve, so the host's call record
/// holds a refusal and a success with known arguments.
pub fn program_source() -> String {
  "import cap/fs\n"
  <> "import cap/proc\n"
  <> "import cap/report\n"
  <> "import gleam/int\n"
  <> "import gleam/string\n"
  <> "\n"
  <> "pub fn main() -> report.Outcome {\n"
  <> "  let _refused = fs.read(\"notes.txt\")\n"
  <> "  case proc.run(proc.command([\"/bin/echo\", \""
  <> echoed
  <> "\"])) {\n"
  <> "    Ok(output) ->\n"
  <> "      report.text(\n"
  <> "        \"echo=\"\n"
  <> "        <> string.trim(output.stdout)\n"
  <> "        <> \" exit=\"\n"
  <> "        <> int.to_string(output.exit_code),\n"
  <> "      )\n"
  <> "    Error(_error) -> report.failure(\"proc.run did not settle\")\n"
  <> "  }\n"
  <> "}\n"
}

// --- how long a jailed test is allowed to take ----------------------------

/// The ceiling on one test in this file.
///
/// Not a budget — a deadlock ceiling. Measured on this tree with a real
/// bubblewrap jail engaged, the four tests here cost 1.0 s, 1.0 s, 4.2 s
/// and 7.1 s, and 6 s of that last one is the deliberately short deadline
/// `a_runaway_program_dies_at_its_deadline` sets for itself rather than
/// work. The ceiling is deliberately *not* sized from those numbers,
/// because the case a ceiling exists for is not the normal one.
///
/// It is sized from what the code under test is *allowed* to consume
/// before something in Loom is obliged to speak. Per `rig.base_policy`
/// and the e2e's own config, one end-to-end run may legitimately spend
/// 120 s inside the hermetic build (`cpu_s`/`wall_s` are 120 s and 180 s;
/// `timeout_ms` is 120 s) plus a 10 s settle margin, then 30 s waiting
/// for the satellite to accept, then 60 s in a cap call: about 225 s of
/// sanctioned waiting before every layer has had its say.
///
/// That matters because when a jailed stage wedges, Loom is the thing
/// that should report it — "the hermetic build hit its wall limit and was
/// killed", or a `BuildRejected` carrying the compiler's own diagnostics
/// — since Loom knows what it was doing and eunit does not. A ceiling
/// below Loom's own limits takes that away and substitutes an anonymous
/// stack trace.
///
/// Which is exactly what happened. This suite spent its whole life under
/// eunit's *inherited* budget — gleeunit asks for `ScaleTimeouts(10)` over
/// eunit's 5-second default, so 50 seconds nobody in this tree chose. When
/// a real jail exposed the /dev masking bug behind issue #37 (see
/// `jail.BwrapArgs`), the guillotine fell at 50 s and reported `Timeout`
/// at a line number. Re-run against the same bug with this ceiling in
/// place, the failure arrives at 121 s reading `compile_failed`,
/// `build_rejected`, and the compiler's own text — the RLIMIT_CPU ceiling
/// of 120 s killing the spinning BEAM, reported by the layer that set it.
/// That is the sentence that points at the bug. A number chosen from the
/// stopwatch would have re-created the useless one.
///
/// 300 s: above the ~225 s of waiting the stack may legitimately do,
/// above the 120 s at which the worst real wedge observed here reports
/// itself, ~42x the slowest healthy test, and comfortably inside the
/// 45-minute cap on the `jail-linux` job that runs this suite for real.
const jailed_test_timeout_seconds = 300

/// gleeunit runs eunit with `ScaleTimeouts(10)`, and that scale is applied
/// to *every* timeout — including one a generator asks for explicitly, not
/// only to eunit's 5-second default. So the number handed to eunit has to
/// be the number we want divided by ten, and a reader who takes
/// `Timeout(300, _)` at face value would be setting fifty minutes: past
/// the 45-minute cap on the job that runs this, which turns a wedged test
/// into a killed CI job instead of a reported failure. Stated here rather
/// than folded into the constant, because the arithmetic is the whole
/// trap. (It is also how eunit's unchosen default came out as the 50 s
/// that guillotined this suite: 5 x 10.)
const gleeunit_timeout_scale = 10

/// The eunit test representation, built in Gleam rather than through FFI.
/// A Gleam constructor with fields compiles to a tagged Erlang tuple, so
/// `Timeout(300, body)` is literally `{timeout, 300, Body}` — which is
/// what eunit reads back from a zero-arity `*_test_` *generator* function.
/// (`*_test` without the trailing underscore is a plain test and takes
/// eunit's default; the underscore is what makes the timeout reachable at
/// all from a gleeunit suite.)
pub type EunitTest {
  Timeout(seconds: Int, body: fn() -> Nil)
}

fn jailed(body: fn() -> Nil) -> EunitTest {
  Timeout(jailed_test_timeout_seconds / gleeunit_timeout_scale, body)
}

// --- the four scenarios ---------------------------------------------------

pub fn code_mode_end_to_end_test_() -> EunitTest {
  jailed(fn() {
    case rig.prerequisites() {
      Error(reason) -> io.println_error("SKIP code_mode_end_to_end: " <> reason)
      Ok(prerequisites) -> run_end_to_end(prerequisites)
    }
  })
}

/// The pinned JSON package must compile and run in the actual satellite,
/// not merely pass the import allowlist.
pub fn json_decoding_runs_in_a_jailed_satellite_test_() -> EunitTest {
  jailed(fn() {
    case rig.prerequisites() {
      Error(reason) ->
        io.println_error(
          "SKIP json_decoding_runs_in_a_jailed_satellite: " <> reason,
        )
      Ok(prerequisites) -> run_json(prerequisites)
    }
  })
}

pub fn hermetic_build_refuses_a_transitive_import_test_() -> EunitTest {
  jailed(fn() {
    case rig.prerequisites() {
      Error(reason) ->
        io.println_error(
          "SKIP hermetic_build_refuses_a_transitive_import: " <> reason,
        )
      Ok(prerequisites) -> run_transitive_import(prerequisites)
    }
  })
}

pub fn a_runaway_program_dies_at_its_deadline_test_() -> EunitTest {
  jailed(fn() {
    case rig.prerequisites() {
      Error(reason) ->
        io.println_error(
          "SKIP a_runaway_program_dies_at_its_deadline: " <> reason,
        )
      Ok(prerequisites) -> run_deadline(prerequisites)
    }
  })
}

pub fn an_approved_escalation_widens_an_execution_test_() -> EunitTest {
  jailed(fn() {
    case rig.prerequisites() {
      Error(reason) ->
        io.println_error(
          "SKIP an_approved_escalation_widens_an_execution: " <> reason,
        )
      Ok(prerequisites) -> run_widened(prerequisites)
    }
  })
}

pub fn a_type_error_comes_back_in_band_test_() -> EunitTest {
  jailed(fn() {
    case rig.prerequisites() {
      Error(reason) ->
        io.println_error("SKIP a_type_error_comes_back_in_band: " <> reason)
      Ok(prerequisites) -> run_type_error(prerequisites)
    }
  })
}

/// A program that uses `int` and `list` without importing them is rebuilt once
/// with the imports the compiler hinted, by the real compiler in the real
/// jail, and then runs.
pub fn a_missing_import_is_added_and_the_program_runs_test_() -> EunitTest {
  jailed(fn() {
    case rig.prerequisites() {
      Error(reason) ->
        io.println_error(
          "SKIP a_missing_import_is_added_and_the_program_runs: " <> reason,
        )
      Ok(prerequisites) -> run_missing_import(prerequisites)
    }
  })
}

/// A hinted module the vetting policy does not admit is never added: the
/// rewrite fails vetting, and the first build's failure stands unchanged.
pub fn a_missing_import_the_policy_refuses_is_not_added_test_() -> EunitTest {
  jailed(fn() {
    case rig.prerequisites() {
      Error(reason) ->
        io.println_error(
          "SKIP a_missing_import_the_policy_refuses_is_not_added: " <> reason,
        )
      Ok(prerequisites) -> run_refused_import(prerequisites)
    }
  })
}

/// A program whose only faults are unused imports and an unused lambda
/// argument is rebuilt once with them repaired, by the real compiler in the
/// real jail, and then runs.
pub fn an_unused_import_is_removed_and_the_program_runs_test_() -> EunitTest {
  jailed(fn() {
    case rig.prerequisites() {
      Error(reason) ->
        io.println_error(
          "SKIP an_unused_import_is_removed_and_the_program_runs: " <> reason,
        )
      Ok(prerequisites) -> run_unused_import(prerequisites)
    }
  })
}

/// A program whose only fault is an unused variable in a `case` pattern is
/// rebuilt once with it underscored, by the real compiler in the real jail,
/// and then runs.
pub fn an_unused_case_pattern_variable_is_underscored_and_runs_test_() -> EunitTest {
  jailed(fn() {
    case rig.prerequisites() {
      Error(reason) ->
        io.println_error(
          "SKIP an_unused_case_pattern_variable_is_underscored_and_runs: "
          <> reason,
        )
      Ok(prerequisites) -> run_unused_pattern(prerequisites)
    }
  })
}

/// An unused `Error(e) ->` beside a real type error is underscored and the
/// build runs again, so the failure the model reads is the type error alone.
pub fn an_unused_case_pattern_variable_beside_an_error_is_not_reported_test_() -> EunitTest {
  jailed(fn() {
    case rig.prerequisites() {
      Error(reason) ->
        io.println_error(
          "SKIP an_unused_case_pattern_variable_beside_an_error_is_not_reported: "
          <> reason,
        )
      Ok(prerequisites) -> run_unused_pattern_beside_error(prerequisites)
    }
  })
}

// --- the happy path -------------------------------------------------------

fn run_end_to_end(prerequisites: Prerequisites) -> Nil {
  let live = rig.start(name: "happy", prerequisites:, pool_size: 3)
  let execution =
    codemode.execute(program_source(), exec_config(live, prerequisites, "e2e"))

  let assert codemode.Ran(source:, artifact:, outcome:) = execution.outcome
    as "the program must vet, compile, and run to an outcome"
  // The source handed back for the durable entry is the source submitted.
  assert source == program_source()
  // A real artifact: the generated entry really was compiled, and the
  // manifest hash is a content address over the whole compiled set.
  assert artifact.entry_module == compile.entry_module
  assert string.starts_with(artifact.manifest_hash, "sha256-")
  assert simplifile.is_file(
      artifact.beam_dir <> "/" <> compile.entry_module <> ".beam",
    )
    == Ok(True)
  // The structured outcome carries what the jailed `/bin/echo` printed —
  // through the cap channel, the broker's policy check, a second jail, and
  // back. Nothing here is scraped from stdout.
  let assert satellite.Completed(msgpack.StringValue(text)) = outcome
    as "the program must complete with a text outcome"
  assert text == expected_outcome

  // The host's own record of what the program did, which is not read from
  // anything the program returned: one refused call and one that settled,
  // in the order the program made them. The summaries are the allowlisted
  // ones, the path and the executable with its argument count, and the
  // `echoed` text, which is an argument, appears in neither.
  assert execution.calls.total == 2
  assert execution.calls.failed == 1
  let assert [refused, settled] = execution.calls.items
  assert refused.cap == "fs.read"
  assert refused.args == option.Some("notes.txt")
  assert refused.status == call_record.CallFailed
  assert refused.error == option.Some("unsupported_cap")
  assert settled.cap == "proc.run"
  assert settled.args == option.Some("echo +1 args")
  assert settled.status == call_record.CallOk
  assert settled.start_ms >= refused.start_ms

  // Act two: the same build root again, with a stale artifact planted in
  // it. A build root is meant to be fresh, and this one is not — the
  // builder must clear what a previous run left rather than let it join
  // the artifact and its content address.
  let stale = artifact.beam_dir <> "/stale.beam"
  let assert Ok(Nil) = simplifile.write(to: stale, contents: "not a beam")
  let repeat =
    codemode.execute(
      program_source(),
      exec_config(live, prerequisites, "e2e-again"),
    )
  let assert codemode.Ran(artifact: again, outcome: repeated, ..) =
    repeat.outcome
    as "the pipeline must be repeatable over the same build root"
  assert repeated == outcome
  assert !rig.exists(stale)
  assert again.manifest_hash == artifact.manifest_hash

  // Why the two hashes agree, rather than that they happened to. Every
  // dependency's compiled bytes must be the seed's own, byte for byte: a
  // build root recompiles the program and nothing else. The hash was
  // unstable while that was untrue, because a recompiled module records
  // the build root's path in its own chunks, and which modules were
  // recompiled depended on the order the host's filesystem handed back
  // the seed's directories.
  assert_dependencies_came_from_the_seed(live, prerequisites)

  // The acceptance issue #5 asks for: a *healthy* run — this one, the one
  // everybody actually runs — carries the enforcement report for both
  // jailed stages, not just the build's. The node's used to arrive (when
  // it arrived at all) after the outcome had already been reported, so a
  // green run could not prove the jail engaged at all.
  //
  // What is asserted is that each stage reported; *what* it reported is
  // printed, not asserted, because that is a property of the kernel this
  // runs on rather than of the harness.
  assert_both_stages_reported(execution.enforcement)
  assert_both_stages_reported(repeat.enforcement)
  announce(execution.enforcement)
  rig.stop(live)
}

// Every compiled module in the build root that did not come from the
// program's own package is byte-identical to the seed's copy of it.
//
// The comparison is over bytes rather than over the recorded source path
// because bytes are what the content address is taken over: a dependency
// that was recompiled differs from the seed's copy in three chunks, all
// of which carry the absolute path of the directory it was compiled in.
// A dependency that was not recompiled was copied, so it is identical.
fn assert_dependencies_came_from_the_seed(
  live: Rig,
  prerequisites: Prerequisites,
) -> Nil {
  let seed_erlang = prerequisites.seed_root <> "/build/dev/erlang"
  let built_erlang = live.build_root <> "/build/dev/erlang"
  let assert Ok(packages) = simplifile.read_directory(built_erlang)
    as "the build root must hold compiled packages"

  list.each(packages, fn(package) {
    case package == compile.package_name {
      True -> Nil
      False ->
        assert_package_matches_seed(
          seed_erlang <> "/" <> package <> "/" <> build.beam_directory,
          built_erlang <> "/" <> package <> "/" <> build.beam_directory,
          live.build_root <> "/" <> build.beam_directory,
        )
    }
  })
}

// One dependency package's `ebin`, module by module. A package directory
// with no `ebin` is bookkeeping and contributes nothing, exactly as it
// does when the products are gathered.
fn assert_package_matches_seed(
  seeded: String,
  built: String,
  artifact: String,
) -> Nil {
  // Enumerate the seed as well as the residual cache. Moving the modules
  // out of the cache must never turn the comparison into an empty loop.
  case simplifile.read_directory(seeded) {
    Error(_absent) -> Nil
    Ok(files) -> {
      let modules =
        list.filter(files, fn(name) {
          string.ends_with(name, ".beam") || string.ends_with(name, ".app")
        })
      list.each(modules, fn(name) {
        let assert Ok(bytes) = simplifile.read_bits(seeded <> "/" <> name)
          as "the seed module must be readable"
        assert simplifile.read_bits(artifact <> "/" <> name) == Ok(bytes)
          as { "flattened dependency differs from the seed: " <> name }
      })
    }
  }

  case simplifile.read_directory(built) {
    Error(_absent) -> Nil
    Ok(modules) ->
      list.each(modules, fn(module) {
        let from_seed = simplifile.read_bits(seeded <> "/" <> module)
        let from_build = simplifile.read_bits(built <> "/" <> module)

        assert from_build == from_seed
          as { "a dependency was recompiled in the build root: " <> module }
      })
  }
}

// Both jailed stages of an execution said what the kernel applied to them.
// A stage that made no report fails here naming itself, rather than being
// quietly absent from a list.
fn assert_both_stages_reported(reports: enforcement.Enforcement) -> Nil {
  let assert enforcement.Reported(..) = reports.build
    as "the hermetic build must report what its jail enforced"
  let assert enforcement.Reported(..) = reports.node
    as "the satellite node must report what its jail enforced"
  Nil
}

// --- the build-graph gate -------------------------------------------------

fn run_transitive_import(prerequisites: Prerequisites) -> Nil {
  let live = rig.start(name: "transitive", prerequisites:, pool_size: 2)
  // Vetting is deliberately told to allow `core/msgpack`, so this program
  // reaches the compiler. `core` is a dependency of the *prelude*, not of
  // the generated program, and the hermetic build compiles with warnings
  // as errors — so the compiler refuses the import on its own, without
  // vetting's help (M4 triage CH-F1).
  let source =
    "import cap/report\n"
    <> "import core/msgpack\n"
    <> "\n"
    <> "pub fn main() -> report.Outcome {\n"
    <> "  report.value(msgpack.NilValue)\n"
    <> "}\n"
  let execution =
    codemode.execute(
      source,
      codemode.ExecConfig(
        ..exec_config(live, prerequisites, "transitive"),
        vet_policy: vet_policy.new(["cap/report", "core/msgpack"]),
      ),
    )
  let assert codemode.CompileFailed(compile.BuildRejected(diagnostics:)) =
    execution.outcome
    as "importing a transitive dependency must fail the build, not run"
  assert string.contains(diagnostics, "direct dependency")
  assert string.contains(diagnostics, "core")
  // The build really ran — inside a jail — so it reports; the node never
  // existed, and says that rather than nothing at all.
  let assert enforcement.Reported(..) = execution.enforcement.build
    as "a build that rejected a program still reports what confined it"
  let assert enforcement.Unreported(reason) = execution.enforcement.node
  assert string.contains(reason, "did not compile")
  rig.stop(live)
}

// --- the deadline over a real node ----------------------------------------

fn run_deadline(prerequisites: Prerequisites) -> Nil {
  let live = rig.start(name: "deadline", prerequisites:, pool_size: 2)
  // A program that never returns and never makes a capability call. The
  // only thing that can end it is the wall deadline killing the node as a
  // unit — the host's timer plus `broker.abort` plus the jail's own wall
  // limit.
  let source =
    "import cap/report\n"
    <> "\n"
    <> "pub fn main() -> report.Outcome {\n"
    <> "  spin(0)\n"
    <> "}\n"
    <> "\n"
    <> "fn spin(n: Int) -> report.Outcome {\n"
    <> "  case n < 0 {\n"
    <> "    True -> report.text(\"unreachable\")\n"
    <> "    False -> spin(n + 1)\n"
    <> "  }\n"
    <> "}\n"
  let config = exec_config(live, prerequisites, "deadline")
  // Compile under the generous budget the rig hands out, then run under a
  // deliberately short one, so the test spends its seconds on the deadline
  // rather than on the build.
  let assert vet.Passed(vetted) = vet.vet(source, config.vet_policy)
    as "the spinning program must vet"
  let assert Ok(artifact) =
    compile.compile(
      vetted,
      config.compile,
      identity.build_phase(config.identity),
    ).result
    as "the spinning program must compile"
  let #(started, _clock) = clock.read(rig.wall_clock())
  let short = budget.Budget(max_outstanding: 4, deadline_ms: started + 6000)
  let ran =
    satellite.run(
      artifact,
      identity.run_phase(identity.under_budget(config.identity, budget: short)),
      live.broker,
      config.satellite,
      config.launch,
    )
  let #(ended, _clock) = clock.read(rig.wall_clock())
  assert ran.outcome == Error(satellite.DeadlineExceeded)
  // The abort path answers too. This is the case the old side-channel lost
  // most reliably — the host aborts the operation and reports at once —
  // and it is the case where knowing whether the jail held matters most:
  // the program was still running when it was killed.
  //
  // Which of the two answers comes back is the kernel's to decide, and
  // the assertion is careful about the difference. A helper that survived
  // to write `exec_exit` reports its layers. One killed outright by the
  // cancel ladder never wrote one, and says *that* — which is a stage
  // that genuinely made no report, not one whose report lost a race with
  // the teardown. The reason must therefore name the execution's own end,
  // never this harness giving up waiting.
  case ran.node {
    enforcement.Reported(..) -> Nil
    enforcement.Unreported(reason:) -> {
      assert !string.contains(reason, "of teardown")
        as "a lost report must never be dressed up as a stage that had none"
      assert string.contains(reason, "did not settle with an exec_exit")
    }
  }
  io.println(
    "code-mode e2e: " <> rig.enforcement_line("the killed node", ran.node),
  )
  // Not vacuous: the node was alive right up to the deadline. Anything
  // that stopped it earlier — a node that would not boot, a satellite
  // that could not reach the socket — closes the cap channel and settles
  // as `SatelliteGone` within a second, not as a deadline six seconds in.
  assert ended - started >= 5000
  // Teardown really ran: the cap socket and the private token file are
  // gone, so nothing of this execution outlives it on disk. The host
  // reports its result before it finishes cleaning up, so give the
  // teardown a moment rather than racing it.
  assert gone_eventually(live.cap_socket_path)
  assert gone_eventually(live.token_dir <> "/cap-token")
  rig.stop(live)
}

fn gone_eventually(path: String) -> Bool {
  gone_loop(path, 40)
}

fn gone_loop(path: String, attempts: Int) -> Bool {
  case !rig.exists(path) {
    True -> True
    False ->
      case attempts <= 0 {
        True -> False
        False -> {
          process.sleep(50)
          gone_loop(path, attempts - 1)
        }
      }
  }
}

// --- an approved escalation, spent -----------------------------------------

// The acceptance of issue #24, over a real jail: the same program, the
// same narrowed session base, run twice — once with nothing approved and
// once carrying the grant a human would have been asked for — and the
// only difference between them is that the second one runs.
//
// The narrowing is `LOOM_CAP_SOCK`, dropped from the base's environment
// allowlist, and it is chosen because it makes the widening impossible to
// fake. Policy composition takes the meet, so a base that does not *name*
// that variable composes it away and the jailed node comes up unable to
// find the cap socket at all; the launch refuses in band rather than
// starting one. Restoring it takes a grant, grants compose only at the
// run phase, and the program then has to make a genuine capability call
// back over that socket for its outcome to arrive. So the widened run
// producing `expected_outcome` is evidence that the grant reached the
// kernel-facing policy, not just that a list was copied from one record
// into another.
fn run_widened(prerequisites: Prerequisites) -> Nil {
  let live = rig.start(name: "widened", prerequisites:, pool_size: 3)
  let narrowed = narrowed_config(live, prerequisites, "widen")

  // Nothing approved. The base cannot host a satellite and says which
  // name is missing; the node never existed, and the record claims no
  // widening rather than staying silent about one.
  let refused = codemode.execute(program_source(), narrowed)
  let assert codemode.RunFailed(satellite.LaunchRejected(reason:)) =
    refused.outcome
    as "a base that cannot name the cap socket must refuse the launch"
  assert string.contains(reason, "cannot host a satellite")
  assert string.contains(reason, launch.sock_env)
  let assert enforcement.NotWidened(reason: unwidened) = refused.widening
    as "an execution nobody approved must not read as widened"
  assert string.contains(unwidened, "no approved escalation")
  // The build still ran, in its own jail, and reported — a refusal at the
  // launch is not a claim about the stage before it.
  let assert enforcement.Reported(..) = refused.enforcement.build
    as "the hermetic build runs whatever the node's policy says"
  let assert enforcement.Unreported(_) = refused.enforcement.node
    as "no node was launched, so there is nothing for it to report"

  // The same execution under the approval. One grant, attached to the one
  // threaded identity, composed at the launch policy and at the node's own
  // clearance.
  let grants = [policy.GrantEnv(name: launch.sock_env)]
  let widened =
    codemode.execute(
      program_source(),
      codemode.ExecConfig(
        ..narrowed,
        identity: identity.widened_by(narrowed.identity, grants:),
      ),
    )
  let assert codemode.Ran(outcome:, ..) = widened.outcome
    as "the approved grant must let the satellite run"
  let assert satellite.Completed(msgpack.StringValue(text)) = outcome
    as "the widened program must complete with a text outcome"
  // Through the cap channel the grant made reachable, into a second jail,
  // and back.
  assert text == expected_outcome
  assert widened.widening == enforcement.Widened(grants:)
  assert_both_stages_reported(widened.enforcement)
  io.println(
    "code-mode e2e: widened by ["
    <> string.join(list.map(grants, enforcement.grant_label), ", ")
    <> "] — the same base refused this execution unapproved",
  )
  rig.stop(live)
}

// The e2e configuration with one dimension of the session base taken
// away from the *node* alone: the build keeps the rig's own base, so a
// difference between the two runs cannot be a difference in the build.
fn narrowed_config(
  live: Rig,
  prerequisites: Prerequisites,
  step_id: String,
) -> codemode.ExecConfig {
  let full = exec_config(live, prerequisites, step_id)
  let base =
    policy.SandboxPolicy(
      ..live.base_policy,
      env_allow: list.filter(live.base_policy.env_allow, fn(name) {
        name != launch.sock_env
      }),
    )
  codemode.ExecConfig(
    ..full,
    satellite: satellite.SatelliteConfig(..full.satellite, base_policy: base),
  )
}

fn run_unused_pattern(prerequisites: Prerequisites) -> Nil {
  let live = rig.start(name: "unused-pattern", prerequisites:, pool_size: 2)
  let source =
    "import cap/report\n"
    <> "import gleam/int\n"
    <> "\n"
    <> "pub fn main() -> report.Outcome {\n"
    <> "  case int.parse(\"not a number\") {\n"
    <> "    Ok(n) -> report.text(int.to_string(n))\n"
    <> "    Error(e) -> report.text(\"ran\")\n"
    <> "  }\n"
    <> "}\n"
  let execution =
    codemode.execute(source, exec_config(live, prerequisites, "unused-pattern"))
  let assert codemode.Ran(source: ran_source, artifact: _, outcome:) =
    execution.outcome
    as "the unused pattern variable must be underscored and the program run"
  assert string.contains(ran_source, "Error(_e) ->")
  assert outcome == satellite.Completed(value: msgpack.StringValue("ran"))
  assert execution.edits == ["renamed unused pattern variable e to _e (line 7)"]
  rig.stop(live)
}

fn run_unused_pattern_beside_error(prerequisites: Prerequisites) -> Nil {
  let live = rig.start(name: "pattern-and-error", prerequisites:, pool_size: 2)
  let source =
    "import cap/report\n"
    <> "import gleam/int\n"
    <> "\n"
    <> "pub fn main() -> report.Outcome {\n"
    <> "  case int.parse(\"1\") {\n"
    <> "    Ok(n) -> report.text(n)\n"
    <> "    Error(e) -> report.text(\"none\")\n"
    <> "  }\n"
    <> "}\n"
  let execution =
    codemode.execute(
      source,
      exec_config(live, prerequisites, "pattern-and-error"),
    )
  let assert codemode.CompileFailed(compile.BuildRejected(diagnostics:)) =
    execution.outcome
    as "the real error must still fail the build"
  assert string.contains(diagnostics, "Type mismatch")
  assert !string.contains(diagnostics, "Unused variable")
  assert execution.edits == ["renamed unused pattern variable e to _e (line 7)"]
  rig.stop(live)
}

// --- the type checker as argument validator -------------------------------

fn run_type_error(prerequisites: Prerequisites) -> Nil {
  let live = rig.start(name: "type-error", prerequisites:, pool_size: 2)
  // A mistyped capability call is caught here, cheaply, before any
  // satellite spins up — the type checker doing double duty as the
  // tool-argument validator.
  let source =
    "import cap/proc\n"
    <> "import cap/report\n"
    <> "\n"
    <> "pub fn main() -> report.Outcome {\n"
    <> "  let _ = proc.run(proc.command(\"not-an-argv\"))\n"
    <> "  report.text(\"unreachable\")\n"
    <> "}\n"
  let execution =
    codemode.execute(source, exec_config(live, prerequisites, "type-error"))
  let assert codemode.CompileFailed(compile.BuildRejected(diagnostics:)) =
    execution.outcome
    as "a type error must come back in band"
  assert string.contains(diagnostics, "Type mismatch")
  rig.stop(live)
}

fn run_unused_import(prerequisites: Prerequisites) -> Nil {
  let live = rig.start(name: "unused-import", prerequisites:, pool_size: 2)
  let source =
    "import cap/report\n"
    <> "import gleam/int\n"
    <> "import gleam/list.{length, map}\n"
    <> "\n"
    <> "pub fn main() -> report.Outcome {\n"
    <> "  let _ = list.map([\"x\"], fn(x) { \"y\" })\n"
    <> "  case length([\"ran\"]) {\n"
    <> "    1 -> report.text(\"ran\")\n"
    <> "    _ -> report.text(\"unexpected\")\n"
    <> "  }\n"
    <> "}\n"
  let execution =
    codemode.execute(source, exec_config(live, prerequisites, "unused-import"))
  let assert codemode.Ran(source: ran_source, artifact:, outcome:) =
    execution.outcome
    as "the unused import must be removed and the program must run"

  // What ran is the program without the unused module and the unused
  // member, and the artifact's address is over what was built from it.
  assert ran_source
    == "import cap/report\nimport gleam/list.{length}\n\npub fn main() -> report.Outcome {\n  let _ = list.map([\"x\"], fn(_x) { \"y\" })\n  case length([\"ran\"]) {\n    1 -> report.text(\"ran\")\n    _ -> report.text(\"unexpected\")\n  }\n}\n"
  assert string.starts_with(artifact.manifest_hash, "sha256-")
  assert outcome == satellite.Completed(value: msgpack.StringValue("ran"))
  assert execution.edits
    == [
      "removed unused import gleam/int (line 2)",
      "removed unused import gleam/list.{map} (line 3)",
      "renamed unused argument x to _x (line 6)",
    ]
  rig.stop(live)
}

fn run_missing_import(prerequisites: Prerequisites) -> Nil {
  let live = rig.start(name: "missing-import", prerequisites:, pool_size: 2)
  let source =
    "import cap/report\n"
    <> "\n"
    <> "pub fn main() -> report.Outcome {\n"
    <> "  report.text(int.to_string(list.length([1, 2])))\n"
    <> "}\n"
  let execution =
    codemode.execute(source, exec_config(live, prerequisites, "missing-import"))
  let assert codemode.Ran(source: ran_source, outcome:, ..) = execution.outcome
    as "the missing imports must be added and the program must run"

  // The imports go after the last line, so no line of the program moved.
  assert ran_source == source <> "import gleam/int\nimport gleam/list\n"
  assert outcome == satellite.Completed(value: msgpack.StringValue("2"))
  assert execution.edits
    == [
      "added missing import gleam/int (line 6)",
      "added missing import gleam/list (line 7)",
    ]
  rig.stop(live)
}

fn run_refused_import(prerequisites: Prerequisites) -> Nil {
  let live = rig.start(name: "refused-import", prerequisites:, pool_size: 2)
  let source =
    "import cap/report\n"
    <> "\n"
    <> "pub fn main() -> report.Outcome {\n"
    <> "  io.println(\"x\")\n"
    <> "  report.text(\"ran\")\n"
    <> "}\n"
  let execution =
    codemode.execute(source, exec_config(live, prerequisites, "refused-import"))
  let assert codemode.CompileFailed(compile.BuildRejected(diagnostics:)) =
    execution.outcome
    as "a hint for a module the policy refuses must leave the failure"

  // The compiler did hint the import, so it was the re-vet that refused it.
  assert string.contains(
    diagnostics,
    "Hint: Did you mean to import `gleam/io`?",
  )
  assert execution.edits == []
  rig.stop(live)
}

/// The `cap/lsp_sql` recipe the description shows must compile against the
/// real prelude. It is not run to a result: there is no language server
/// here, so the program's own `collect` fails and it returns that failure,
/// which is a `Ran` outcome all the same.
pub fn the_lsp_sql_recipe_compiles_test_() -> EunitTest {
  jailed(fn() {
    case rig.prerequisites() {
      Error(reason) ->
        io.println_error("SKIP the_lsp_sql_recipe_compiles: " <> reason)
      Ok(prerequisites) -> run_lsp_sql_recipe(prerequisites)
    }
  })
}

fn run_lsp_sql_recipe(prerequisites: Prerequisites) -> Nil {
  let live = rig.start(name: "lsp-sql-recipe", prerequisites:, pool_size: 2)
  let execution =
    codemode.execute(
      codemode_recipes.lsp_sql_skeleton(),
      codemode.ExecConfig(
        ..exec_config(live, prerequisites, "lsp-sql-recipe"),
        vet_policy: vet_policy.default() |> vet_policy.allow("cap/lsp_sql"),
      ),
    )
  let assert codemode.Ran(..) = execution.outcome
    as "the documented lsp_sql recipe must vet, compile and run"
  assert execution.edits == []
  rig.stop(live)
}

/// The search recipe the description shows a search-only seam must vet under
/// that seam's own allowlist and compile against the real prelude. It is not
/// run to a result: this rig serves no search arm, so each call answers in
/// band and the program reports that, which is a `Ran` outcome all the same.
pub fn the_search_recipe_vets_and_compiles_under_a_search_only_policy_test_() -> EunitTest {
  jailed(fn() {
    case rig.prerequisites() {
      Error(reason) ->
        io.println_error(
          "SKIP the_search_recipe_vets_and_compiles_under_a_search_only_policy: "
          <> reason,
        )
      Ok(prerequisites) -> run_search_recipe(prerequisites)
    }
  })
}

// The allowlist of a seam admitting only search: the same modules the tools
// test builds the description from.
fn search_only_policy() -> vet_policy.VetPolicy {
  vet_policy.new([
    "cap/report", "cap/search", "gleam/int", "gleam/list", "gleam/string",
  ])
}

fn run_search_recipe(prerequisites: Prerequisites) -> Nil {
  let source = codemode_recipes.search()

  // Vetting alone, under the narrow policy, before any build.
  let assert vet.Passed(_) = vet.vet(source, search_only_policy())
    as "the search recipe must vet under a search-only policy"

  let live = rig.start(name: "search-recipe", prerequisites:, pool_size: 2)
  let execution =
    codemode.execute(
      source,
      codemode.ExecConfig(
        ..exec_config(live, prerequisites, "search-recipe"),
        vet_policy: search_only_policy(),
      ),
    )
  let assert codemode.Ran(..) = execution.outcome
    as "the documented search recipe must vet, compile and run"
  assert execution.edits == []
  rig.stop(live)
}

pub fn the_lsp_edit_recipe_compiles_test_() -> EunitTest {
  jailed(fn() {
    case rig.prerequisites() {
      Error(reason) ->
        io.println_error("SKIP the_lsp_edit_recipe_compiles: " <> reason)
      Ok(prerequisites) -> run_lsp_edit_recipe(prerequisites)
    }
  })
}

fn run_lsp_edit_recipe(prerequisites: Prerequisites) -> Nil {
  let live = rig.start(name: "lsp-edit-recipe", prerequisites:, pool_size: 2)
  let execution =
    codemode.execute(
      codemode_recipes.lsp_edit(),
      codemode.ExecConfig(
        ..exec_config(live, prerequisites, "lsp-edit-recipe"),
        vet_policy: vet_policy.default() |> vet_policy.allow("cap/lsp"),
      ),
    )
  let assert codemode.Ran(..) = execution.outcome
    as "the documented lsp_edit recipe must vet, compile and run"
  assert execution.edits == []
  rig.stop(live)
}

// Execute the documented example verbatim, so the JSON API shown to a
// reader is checked against the pinned compiler seed and satellite runtime.
fn run_json(prerequisites: Prerequisites) -> Nil {
  let live = rig.start(name: "json", prerequisites:, pool_size: 2)
  let assert Ok(source) =
    simplifile.read("../../docs/examples/json_reviews.gleam")
    as "the documented JSON example must be readable"
  let execution =
    codemode.execute(source, exec_config(live, prerequisites, "json"))
  let assert codemode.Ran(outcome:, ..) = execution.outcome
    as "JSON imports must vet, compile, and execute with the pinned seed"
  let assert satellite.Completed(msgpack.StringValue(text)) = outcome
    as "JSON filtering must return an encoded result"
  assert text == "{\"approved\":[7]}"
  rig.stop(live)
}

// --- wiring ---------------------------------------------------------------

fn exec_config(
  live: Rig,
  prerequisites: Prerequisites,
  step_id: String,
) -> codemode.ExecConfig {
  let #(now, _clock) = clock.read(rig.wall_clock())
  let deadline = now + 180_000
  let path = rig.toolchain_path(prerequisites)
  let pooled = budget.Budget(max_outstanding: 4, deadline_ms: deadline)
  codemode.ExecConfig(
    vet_policy: vet_policy.default(),
    compile: compile.CompileConfig(
      build_root: live.build_root,
      dependencies: compile.default_dependencies(),
      generated: [],
      build: build.builder(build.BuildConfig(
        observe: tool.ignore_output(),
        broker: live.broker,
        seed_root: prerequisites.seed_root,
        gleam_path: prerequisites.gleam_path,
        base_policy: live.base_policy,
        toolchain_roots: live.base_policy.readable_roots,
        demand: exec.BestEffort,
        env: [#("PATH", path)],
        dependencies: compile.default_dependencies(),
        timeout_ms: 120_000,
      )),
    ),
    broker: live.broker,
    // One identity for the whole execution, with the hermetic build
    // accounted separately: a different jail under a different policy,
    // finished before the node starts, so the two pooled caps are never
    // live at once. `-build` is the derived sub-step, not a second
    // identity the caller wrote.
    identity: identity.for_execution(
      op_id: op_id(now),
      step_id:,
      budget: pooled,
    )
      |> identity.with_own_build_ledger,
    satellite: satellite.SatelliteConfig(
      base_policy: live.base_policy,
      demand: exec.BestEffort,
      env: [#("PATH", path)],
      cwd: live.workspace,
      cap_socket_path: live.cap_socket_path,
      entropy: token.production_entropy(),
      clock: rig.wall_clock(),
      write_token_file: satellite.private_token_writer(live.token_dir),
      unlink_token_file: satellite.unlink_token_file,
      precheck: satellite.no_precheck,
      settled: satellite.unwatched,
      router: satellite.default_router,
      ceilings: [],
      call_timeout_ms: 60_000,
    ),
    launch: launch.launcher(launch.LaunchConfig(
      broker: live.broker,
      clock: rig.wall_clock(),
      erl_path: prerequisites.erl_path,
      host_mounts: rig.toolchain_mounts(prerequisites),
      demand: exec.BestEffort,
      accept_timeout_ms: 30_000,
    )),
  )
}

fn op_id(now: Int) -> ids.OpId {
  let generator = ids.generator(rig.wall_clock(), seed: now)
  let #(op, _generator) = ids.mint_op(generator)
  op
}

// Prints what the running kernel actually enforced, and says plainly when
// the hermeticity claim was not proven here rather than letting a green
// test imply it was.
fn announce(reports: enforcement.Enforcement) -> Nil {
  io.println(
    "code-mode e2e: "
    <> rig.enforcement_line("the hermetic build", reports.build),
  )
  io.println(
    "code-mode e2e: "
    <> rig.enforcement_line("the satellite node", reports.node),
  )
  let network_off =
    list.any([reports.build, reports.node], fn(report) {
      let #(applied, _skipped) = enforcement.layers(report)
      list.any(applied, fn(layer) {
        list.contains(["seccomp-net", "seatbelt-net"], layer)
      })
    })
  case network_off {
    True ->
      io.println(
        "code-mode e2e: network-off ENFORCED — the hermetic build could not "
        <> "have reached the network",
      )
    False ->
      io.println(
        "code-mode e2e: network-off NOT ENFORCED on this kernel — the build "
        <> "ran offline, but this run does NOT prove it could not reach the "
        <> "network; see `make selftest`",
      )
  }
}
