//// The `code_mode` tool: the model writes a *program* instead of a call.
////
//// One tool over one **CodeMode** seam. The model submits a Gleam
//// program; the harness vets it, compiles it hermetically, runs it in a
//// jailed satellite whose only reachable effect is one capability channel
//// back to the broker, and returns one structured result. Ten dependent
//// steps become one execution, and the intermediate payloads stay inside
//// the program instead of landing in the context
//// (`docs/architecture/code-mode.md`).
////
//// ## Flow
////
//// `tools` → `tool_for` → `run` → `run_program` → `once_more_if_approved` → `render`
////
//// 1. `tools` and `tool_for` build the one `Tool`; its schema and
////    `description` depend on which seams and background mode the host serves.
//// 2. `run` reads the mode argument: a plain run and a launch go to
////    `run_program`, the other commands to `interact`.
//// 3. `run_program` chooses exactly one source with `source_input`, picks
////    the seam with `chosen_seam`, and authorizes the call before
////    `load_source` reads a source file through `fs.read_text`.
//// 4. `request` builds the `Request` that crosses the seam; the model
////    supplies inline source or a file path and the budget and nothing else.
////    A retry retains the loaded source and never reopens the file.
//// 5. `once_more_if_approved` submits a synchronous run and, if a policy
////    refusal stopped it and a human approved, exactly once more.
//// 6. `render` turns the `Execution` into the model's answer:
////    `vet_outcome`, `compile_outcome`, `run_failed_outcome` or
////    `ran_outcome`, each in band and none a crash.
//// 7. `bounded_success` and `bounded_failure` cap the output, and
////    `sandbox_text` says which enforcement layers actually applied.
////
//// ## Which seam a submission is judged against
////
//// A submission is judged against one installed mode. On the default
//// server, both **workspace** and **orchestration** admit the full effect
//// and child-operation capability set. An operator may install a narrower
//// workspace-only host (`docs/architecture/code-mode.md`, "Two seams").
//// Which of them a host serves is the host's decision; which of the ones
//// it serves a *submission* wants is the model's, named in the call's
//// `seam` argument and defaulting to whichever the host put first.
////
//// The choice appears in the schema exactly when there is a choice: a
//// host serving one seam renders neither the argument nor a second
//// import list, so it pays nothing for a decision its model cannot make.
//// A seam this host does not serve is refused in the shell before the
//// pipeline is called, naming the ones it does — never quietly
//// reinterpreted as the other seam, because a submission judged against
//// an allowlist it did not ask for is a refusal the model cannot act on
//// and, in the other direction, a widening nobody chose.
////
//// ## Why a seam rather than a direct call
////
//// `codemode` depends on `tools` — its capability router renders a
//// `tool.Collected` into a `cap_result` — so `tools` cannot depend on
//// `codemode` without drawing a cycle. The pipeline therefore reaches
//// this tool exactly the way the messaging plane reaches `tools/agent`: a
//// record of closures declared here in plain data and filled by the one
//// package that can see both ends (`client/codemode` in production, a
//// fake in tests). Every type crossing the seam is mirrored here rather
//// than imported, which is also what keeps the vocabulary the model reads
//// stable when the pipeline's internal one moves.
////
//// ## In-band repair is the whole point
////
//// Vetting exists so that a program which asks for something it may not
//// have is *refused with an explanation* rather than run. That is only
//// worth anything if the explanation reaches the model: every rejection
//// comes back naming the rule it broke, the offending import or
//// attribute, and a bounded source excerpt beside its byte offset, with the
//// allowlist it was judged against — everything needed to fix the
//// program and resubmit without a human in the loop. A compile error gets
//// the same treatment for the same reason, and it is the cheap signal:
//// Gleam's type checker doubles as the capability-argument validator, so
//// a mistyped `proc.run` is caught before any node spins up.
////
//// Nothing here crashes. A refusal, a type error, a dead satellite and a
//// program that reported its own failure are all ordinary `is_error` tool
//// results — data the model reads and reacts to.
////
//// ## What the result does not claim
////
//// A jail is only as strong as the kernel under it. The seam hands back
//// whatever enforcement report the helper produced for each stage that
//// ran, and the result says out loud when a layer was skipped or when no
//// report came back at all. A tool result must never imply confinement
//// that was not applied.

import broker/escalation.{type Denial}
import broker/exec.{type EnforcementDemand}
import broker/policy.{type Grant, type SandboxPolicy}
import core/ids.{type OpId}
import core/json.{type JsonValue}
import core/msgpack.{type MsgPackValue}
import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import tools/blob
import tools/call_record.{type CallLog}
import tools/codemode_pointer
import tools/codemode_recipes
import tools/directory_access
import tools/fs
import tools/permissions
import tools/prelude
import tools/proc_failure.{type ProcFailure}
import tools/tool.{type Ctx, type Tool, type ToolOutcome}

// Source selection is decided before authority or I/O. A loaded file then
// becomes the same immutable request source as an inline submission.
type SourceInput {
  InlineSource(source: String)
  FileSource(path: String)
}

/// The name the model calls this tool by.
pub const tool_name = "code_mode"

// --- what crosses the seam -------------------------------------------------

/// Which of the two seams a submission is judged and routed under.
/// Mirrors `codemode/vet/policy.Seam`, which owns the closed set — two
/// variants and no third, because "which capabilities travel together"
/// is a decision the vetting policy makes and this side only names.
pub type Seam {
  /// The default program mode, with effects and child operations.
  WorkspaceSeam

  /// An alternate program mode with the same full capability set on the
  /// default server.
  OrchestrationSeam
}

/// The name a model names a seam by, in the tool's arguments and in
/// every refusal that has to say which seam a program was judged
/// against.
///
/// ## Examples
///
/// ```gleam
/// assert codemode.seam_name(codemode.WorkspaceSeam) == "workspace"
/// ```
///
pub fn seam_name(seam: Seam) -> String {
  case seam {
    WorkspaceSeam -> "workspace"
    OrchestrationSeam -> "orchestration"
  }
}

/// What one seam offers a submission judged against it.
///
/// Constructor invariants: `allowed_imports` is the vetting allowlist
/// that seam's submissions are actually judged against and
/// `serviced_caps` the capability names that seam's router actually
/// maps, both read off the running policy rather than copied, so the
/// sentence the model is charged for cannot drift from what refuses it.
pub type SeamOffer {
  SeamOffer(
    seam: Seam,
    /// The modules a submission naming this seam may import.
    allowed_imports: List(String),
    /// The capability names this seam's router services today; every
    /// other one compiles and then answers `unsupported_cap`.
    serviced_caps: List(String),
    /// Rendered module surfaces this host generated at boot, appended
    /// after the committed ones.
    ///
    /// The committed artifact (`tools/prelude`) is the public surface of
    /// the *shipped* prelude, generated at build time and gated by
    /// `make prelude-check`. A per-server `cap/mcp/<server>` façade
    /// cannot be in it: it is generated from one host's configured
    /// server's own `tools/list`, so it exists only where that server is
    /// configured. Both are rendered the same way and read the same way
    /// by a model; the split is about where the bytes come from, not
    /// about what they are.
    ///
    /// The entries are already-rendered blocks, in the order the host
    /// wants them read. Empty on a host that generated nothing, which is
    /// every host until an operator configures an MCP server.
    extra_surfaces: List(String),
  )
}

/// The seams a host serves: the one a submission that names none is
/// judged against, and any other it will also accept.
///
/// A record with a named `default` rather than a list, so a host cannot
/// offer nothing at all and there is never a question of which seam an
/// unnamed submission gets. The set of *seams* is closed at two
/// (`Seam`), so `alternates` holds at most one useful entry; it is a
/// list only because nothing here needs to know that.
pub type Seams {
  Seams(default: SeamOffer, alternates: List(SeamOffer))
}

/// Every seam this host serves, the default first — the order the tool's
/// description names them in.
///
/// ## Examples
///
/// ```gleam
/// // list.length(codemode.offered(seam.seams)) == 2
/// ```
///
pub fn offered(seams: Seams) -> List(SeamOffer) {
  [seams.default, ..seams.alternates]
}

/// Who is calling and what they submitted, in the driver's own durable
/// coordinates.
///
/// Constructor invariants: every field but `source` and `within_ms` comes
/// from the dispatching `Ctx`, never from the model's arguments —
/// `{op_id, step_id}` in particular *is* the execution identity the broker
/// pools budget under, so a value invented here would mint a second budget
/// and put the execution beyond the reach of the operation's abort.
/// `within_ms` is already clamped to `max_within_ms` when it arrives,
/// and `seam` is one the host actually serves — the shell resolves the
/// model's argument against `CodeMode.seams` and refuses an unserved one
/// before `execute` is ever called.
pub type Request {
  Request(
    /// The submitted program, verbatim.
    source: String,
    /// The seam this submission is judged and routed under.
    seam: Seam,
    /// The strand whose driver dispatched the call.
    strand: String,
    /// The pooled operation id.
    op_id: OpId,
    /// The pooled step id.
    step_id: String,
    /// This call's own index within its step. Carried because a whole
    /// execution shares one `{op_id, step_id}` with every other call in
    /// its batch, so it is the only durable coordinate that tells two
    /// code-mode calls in one step apart — which is what the orchestration
    /// seam derives a child strand's name from.
    source_index: Int,
    /// The workspace root the program runs against.
    workspace: String,
    /// The session base policy this execution is judged against.
    base_policy: SandboxPolicy,
    /// Explicit native filesystem additions captured at tool dispatch.
    directory_access: directory_access.Access,
    /// Enforcement strictness demanded of the jailed stages.
    demand: EnforcementDemand,
    /// The allowlist-constructed child environment.
    env: List(#(String, String)),
    /// The whole execution's wall budget, in milliseconds.
    within_ms: Int,
    /// Grants from escalation approvals consumed for *this* call, if
    /// any. Carried per-request rather than configured on the surface
    /// because an approval is attributable to one call: a grant list on
    /// the seam would be a session-wide widening nobody consented to,
    /// and folding grants into `base_policy` would be a second widening
    /// path that also reaches the hermetic build.
    grants: List(Grant),
    /// Who watches the execution's jailed stages print while they run.
    /// The tool's own `Ctx.observe_output`, carried so the hermetic build
    /// — a long compile with nothing else to show — streams its tail to
    /// a watching terminal the way a `bash` call does (issue #186).
    observe_output: fn(tool.OutputTail) -> Nil,
  )
}

/// The rule a vetting rejection is charged against. Mirrors
/// `codemode/vet.Rule`.
pub type Rule {
  /// An `@external` — or any attribute, the whole class failing closed —
  /// appeared in the submitted source.
  NoForeignInterface

  /// An import named a module that is not a byte-identical reference to an
  /// allowlisted one.
  ImportNotAllowed

  /// The source did not parse. A malformed program is a rejection, not a
  /// crash.
  Unparseable
}

/// Where in the submitted program a rejection sits. Mirrors
/// `codemode/vet.Location`: imports and attributes on non-function
/// definitions carry no span, so those rejections are `Unlocated` and name
/// the offending construct in the detail instead.
pub type Location {
  /// A byte span `[start, end)` in the submitted source.
  SourceSpan(start: Int, end: Int)

  /// A single byte offset (a parse error reports a point, not a span).
  SourcePoint(byte_offset: Int)

  /// No span is available; the detail names the construct.
  Unlocated
}

/// One vetting violation, phrased so the model can repair the program.
pub type Rejection {
  Rejection(rule: Rule, detail: String, location: Location)
}

/// Why a vetted program produced no artifact. Mirrors
/// `codemode/compile.CompileError`.
pub type CompileFailure {
  /// The hermetic workspace could not be prepared. A harness-side fault,
  /// not the program's doing.
  WorkspaceSetupFailed(reason: String)

  /// The compiler rejected the program: a type error or any other build
  /// diagnostic. The one failure the model can always act on.
  BuildRejected(diagnostics: String)

  /// The build could not be run at all — the jail refused it or the helper
  /// died.
  BuildUnavailable(reason: String)

  /// The build claimed success but produced no usable `.beam` set.
  ArtifactIncomplete(reason: String)
}

/// Why a compiled program returned no outcome. Narrows
/// `codemode/satellite.RunError` to the four cases that read differently
/// to a model, keeping the pipeline's own reason text verbatim.
pub type RunFailure {
  /// The wall deadline passed; the satellite was killed as a unit.
  DeadlineExceeded

  /// The satellite died before it reported an outcome.
  SatelliteGone(reason: String)

  /// The execution never started — the token, the host actor, or the
  /// launch itself.
  StartFailed(reason: String)

  /// The capability channel or the terminal frame broke protocol.
  ChannelFaulted(reason: String)
}

/// The structured result a program returns. Mirrors `cap/report.Outcome`
/// as `codemode/satellite` decodes it.
pub type Outcome {
  /// The program finished with this structured value.
  Completed(value: MsgPackValue)

  /// The program failed in a controlled way and said why.
  Errored(message: String, details: MsgPackValue)
}

/// What one jailed stage's helper reported about the layers it actually
/// applied — or why no such report exists. `Unreported` is never a claim
/// that the stage was confined; it is the seam saying, in as many words,
/// that it does not know.
pub type Report {
  /// The helper's ground truth: the layers it applied, the ones it
  /// skipped (`skipped`, named without their `skip:` prefix), and whether
  /// the run counts as degraded.
  Enforced(applied: List(String), skipped: List(String), degraded: Bool)

  /// This stage produced no report, and this is why.
  Unreported(reason: String)
}

/// What the kernel enforced on each of an execution's two jailed stages.
///
/// A record rather than a list, so neither stage can go unmentioned: a
/// seam that named one and omitted the other is exactly what made a green
/// code-mode run unable to prove its jail engaged (issue #5).
pub type Enforcement {
  Enforcement(build: Report, node: Report)
}

/// How far the pipeline got, and what it produced.
pub type ExecResult {
  /// Vetting refused the program; nothing was compiled or run.
  VetRejected(rejections: List(Rejection))

  /// The program vetted but did not compile.
  CompileFailed(failure: CompileFailure)

  /// The program compiled but the satellite returned no outcome.
  RunFailed(failure: RunFailure)

  /// The program ran. `manifest_hash` is the artifact's content address,
  /// the durable fingerprint of exactly what executed.
  Ran(outcome: Outcome, manifest_hash: String)
}

/// Whether a policy refusal stopped this execution before it ran, and
/// therefore whether there is anything a human could be asked about.
///
/// A named two-variant type rather than `Option(Denial)` because the
/// question it answers is not "is there a denial here" but "is this one
/// an approval can overturn" — and because a `deadline_ms` rides with the
/// denial, which an `Option` would have nowhere to put.
///
/// The pipeline clears on policy in three places and only one of them is
/// here. The hermetic build composes with this execution's grants already
/// dropped, so no approval can widen it and a refusal there is an
/// operator's misconfiguration reported in the ordinary `CompileFailed`
/// result. A capability call refused inside a running program is refused
/// after the program has performed effects, and `code_mode` is
/// `replay: tool.Never` precisely because those effects have nothing to
/// reconcile onto — so the one thing an approval buys, a re-execution, is
/// the one thing that must not happen; that refusal is the program's to
/// handle. The seam that fills this field argues both at length
/// (`client/codemode`).
pub type PolicyRefusal {
  /// Nothing this seam offers for a decision. Either no stage was refused
  /// on policy, or the one that was is not one an approval could widen.
  /// The execution may still have failed for any other reason.
  NothingRefused

  /// The **run** phase was refused before the satellite serviced a single
  /// capability call, so nothing of the program ran.
  ///
  /// `denial.wanted` is the exact diff that would let it — derived from
  /// policy composition's own narrowings, never written by hand, because
  /// a human approving a diff that satisfies nothing has been asked a
  /// question with no useful answer. `deadline_ms` is the refused
  /// execution's own budget deadline, the instant past which holding this
  /// call open buys nothing.
  RunRefused(denial: Denial, deadline_ms: Int)
}

/// One whole execution: how it settled, what the kernel really did to
/// each stage of it, and whether policy composition is what stopped it.
///
/// `refusal` is a peer of `enforcement` rather than a field inside it,
/// for the reason `codemode`'s `widening` is: an enforcement report is
/// the helper's verbatim account of what the kernel did to a stage that
/// *ran*, and a refusal is the harness deciding a stage may not run. A
/// harness-side decision folded into that report is exactly the
/// applied-versus-skipped confusion the report exists to prevent.
///
/// `calls` is the host's record of the capability calls the program made
/// (protocol change 060). It sits here beside `enforcement`, and not on
/// `Ran`, because a deadline or a dead satellite settles as `RunFailed`
/// and is exactly when the calls made so far matter. Only the foreground
/// result writers attach it to the stored `details`; `execution_value`,
/// which the background path stores and the model reads, never does.
pub type Execution {
  Execution(
    result: ExecResult,
    enforcement: Enforcement,
    refusal: PolicyRefusal,
    calls: CallLog,
    /// What the harness changed in the submitted program before it ran,
    /// one line per change, such as `removed unused import gleam/int (line
    /// 3)` or an unused argument renamed with a leading underscore. Empty
    /// when the program ran as submitted. The model reads these lines on
    /// success and on failure, and a diagnostic's line numbers then refer
    /// to the program after the changes.
    edits: List(String),
    /// The program's most recent `proc.run` that exited non-zero or timed
    /// out, with the tail of its stderr (`tools/proc_failure`). Only a
    /// program that ended in failure shows it to the model.
    last_failure: Option(ProcFailure),
  )
}

/// One thing this seam may be asked to do with a submitted program.
pub type Submission {
  /// Run one submitted program end to end, now, on this caller's call site.
  Run(Request)

  /// Admit one submitted program to the session's background execution
  /// service, answering with the handle and deadline that admission minted.
  Launch(Request)
}

/// What a `Submission` came back as. The constructor pairs are fixed by the
/// seam's contract — `Run` answers `Synchronous` and `Launch` answers `Admitted` —
/// but Gleam cannot state that, so the mismatched pair names the seam
/// contract the host broke rather than being folded into a catch-all.
pub type SubmissionResult {
  /// The complete synchronous result, including any refusal eligible for retry.
  Synchronous(Execution)

  /// The background service's admission result, never a synchronous execution.
  Admitted(Result(JsonValue, String))
}

/// The code-mode seam: everything this tool may do, as data.
///
/// Constructor invariants: `submit` is total — every failure of every
/// stage is a value in the `SubmissionResult` it returns, and it runs the
/// execution under the `Request`'s own `{op_id, step_id}` rather than
/// minting an identity of its own. A host holds its whole configuration
/// behind this one closure: the registry copies a `CodeMode`, so a second
/// closure that captured the same configuration would double what every
/// copy of the registry pays for it. The historical census in
/// `docs/design-notes/startup-and-memory.md` measured the two Config
/// captures together at 136 KiB, not the saving of this repair. Both
/// execution modes therefore travel through `submit`, and `background`
/// advertises and serves only what the tool cannot ask for there.
/// `seams` names every seam this host serves and, for each, the allowlist a
/// submission naming it is judged against and the capabilities its router
/// maps — published rather than copied, so the sentence the model is
/// charged for on every request cannot drift from the policy the program
/// is judged against. `default_within_ms` is at most `max_within_ms`.
pub type CodeMode {
  CodeMode(
    /// Answers one submission, synchronous or launch, holding the host's
    /// configuration behind this closure alone.
    submit: fn(Submission) -> SubmissionResult,
    /// Optional session-owned execution service: the interactions with
    /// launched executions and the advertisement that launch is served.
    background: Option(Background),
    /// The seams this host serves, the default first.
    seams: Seams,
    /// The wall budget used when the call names none.
    default_within_ms: Int,
    /// The ceiling a call's `within_ms` is clamped to.
    max_within_ms: Int,
  )
}

/// Interactions with a strand-owned background execution handle.
pub type Interaction {
  /// Observe without extending the execution's deadline.
  Check

  /// Observe until terminal or until this bounded wait expires.
  Join

  /// Request cancellation of the execution and its owned children.
  Cancel

  /// Append a JSON value to the execution's durable inbox.
  Send(value: JsonValue)

  /// Append a JSON value to one registered typed endpoint.
  SendTo(endpoint: String, value: JsonValue)
}

/// Host closures behind the asynchronous modes of code_mode.
///
/// Launch is not here: it travels through `CodeMode.submit` so the host's
/// configuration is captured once. What is here is the handle half — the
/// service the session keeps after a launch returns, and the flag the tool
/// shell reads to advertise the launch mode at all.
pub type Background {
  Background(
    /// Authenticates every handle access with the calling strand.
    interact: fn(String, String, Interaction, Int) -> Result(JsonValue, String),
  )
}

/// Generates tool schema properties for background execution mode parameters.
fn async_properties(
  background: Option(Background),
) -> List(#(String, JsonValue)) {
  case background {
    None -> []
    Some(_) -> [
      #(
        "mode",
        tool.enum_property(
          ["run", "launch", "send", "check", "join", "cancel"],
          "run synchronously (default), or launch a fixed-lifetime background execution; check readiness before send",
        ),
      ),
      #(
        "handle",
        tool.string_property(
          "REQUIRED for mode=send, check, join and cancel: the execution "
          <> "handle launch returned. Omit it for run and launch",
        ),
      ),
      #(
        "endpoint",
        tool.string_property(
          "registered endpoint targeted by send; default `default`",
        ),
      ),
      #(
        "value",
        json.Object([
          #(
            "description",
            json.String(
              "REQUIRED for mode=send: the JSON value delivered to the "
              <> "execution's endpoint",
            ),
          ),
        ]),
      ),
    ]
  }
}

// Neither source field is required alone: run and launch require exactly
// one of them, while interactions use a handle and never load source.
/// Formats documentation for the `program` tool property based on mode.
fn program_text(background: Option(Background)) -> String {
  let program =
    "exactly one of program or program_path is required: inline Gleam source defining `pub fn main() -> report.Outcome`, importing `cap/report`"

  // Tailor description depending on whether asynchronous mode is available.
  case background {
    None -> program
    Some(_) ->
      "For mode=run (default) and mode=launch, "
      <> program
      <> ". Omit both for send, check, join and cancel"
  }
}

/// Formats documentation for the `program_path` tool property based on mode.
fn program_path_text(background: Option(Background)) -> String {
  let path =
    "alternative to program: path to a UTF-8 Gleam source file, relative to the workspace or absolute with read authority; loaded once for this invocation"

  // Tailor description depending on whether asynchronous mode is available.
  case background {
    None -> "Exactly one of program or program_path is required; " <> path
    Some(_) ->
      "For mode=run (default) and mode=launch, "
      <> path
      <> ". Supply exactly one source input. Omit both for send, check, join and cancel"
  }
}

/// A host that serves one seam, which is every host until one wires a
/// messaging plane behind the orchestration router.
///
/// ## Examples
///
/// ```gleam
/// // codemode.one_seam(offer).alternates == []
/// ```
///
pub fn one_seam(offer: SeamOffer) -> Seams {
  Seams(default: offer, alternates: [])
}

// --- the tool --------------------------------------------------------------

/// The `code_mode` tool over one seam, as a one-element list so a registry
/// can `list.append` it the way it appends the agent family.
///
/// Registration is gated on a seam existing at all rather than on the tool
/// refusing at call time, and the reason is arithmetic rather than
/// tidiness: the wire tool array is built from the registry, renders ahead
/// of the system prompt, and is the byte prefix of the provider's cached
/// region — so a permanently-refusing definition is paid for on every
/// request of every strand for the life of the session. A host that wired
/// no pipeline simply has no `code_mode`.
///
/// ## Examples
///
/// ```gleam
/// // tool.registry(list.append(core_tools, codemode.tools(seam)))
/// ```
///
pub fn tools(mode: CodeMode) -> List(Tool) {
  [tool_for(mode)]
}

/// The `code_mode` tool itself.
///
/// `replay: tool.Never` is not a hedge. A program's capability calls are
/// arbitrary external effects — a process run, a file written — and
/// nothing about resubmitting the same source makes them idempotent: there
/// is no minted identifier to reconcile onto, the way `agent_spawn` has
/// one, and no digest-bound pre-image, the way `fs_edit` has one. A crash
/// mid-execution must therefore synthesize an interrupted result rather
/// than run the program a second time. `execution_mode: tool.Exclusive`
/// serializes one tool invocation's admission for two reasons: a program may
/// mutate the workspace, and the broker pools budget per `{op_id, step_id}` —
/// a concurrent call in the same step would open that ledger with *its*
/// budget, and a satellite needs two outstanding effects to exist at all.
/// A background launch returns after admission, so exclusivity ends with that
/// invocation; the session-owned execution lifetime is bounded separately by
/// live capacity, cumulative launch count, idle service and wall deadline.
///
/// ## Examples
///
/// ```gleam
/// // codemode.tool_for(seam).name == codemode.tool_name
/// ```
///
pub fn tool_for(mode: CodeMode) -> Tool {
  tool.Tool(
    name: tool_name,
    description: description(mode),
    prompt_snippet: option.Some(
      "Use `code_mode` immediately for a planned batch of reads, searches "
      <> "or checks, or a chain whose intermediate results need no judgment. "
      <> "Filter inside the program; return relevant facts, paths and failures. "
      <> "Use a direct tool when its result needs your judgment before continuing.",
    ),
    schema: tool.object_schema(
      list.flatten([
        [
          #("permissions", permissions.schema()),
          #("program", tool.string_property(program_text(mode.background))),
          #(
            "program_path",
            tool.string_property(program_path_text(mode.background)),
          ),
        ],
        seam_properties(mode.seams),
        async_properties(mode.background),
        [
          #(
            "within_ms",
            tool.integer_property(
              "wall budget for the whole execution — compile included; "
              <> "default "
              <> int.to_string(mode.default_within_ms)
              <> ", clamped to "
              <> int.to_string(mode.max_within_ms),
            ),
          ),
        ],
      ]),
      [],
    ),
    replay: tool.Never,
    execution_mode: tool.Exclusive,
    requirements:,
    run: fn(ctx, args) { run(mode, ctx, args) },
  )
}

// The `seam` argument exists exactly when this host serves more than one
// seam. A single-seam host renders no property at all rather than an
// enum of one: the schema is part of the tool bytes, which render ahead
// of the system prompt and are the byte prefix of the provider's cached
// region, so an argument with one legal value would be paid for on every
// request of every strand to tell the model about a decision it cannot
// make.
/// Generates tool schema property for `seam` if multiple seams are offered.
fn seam_properties(seams: Seams) -> List(#(String, JsonValue)) {
  case seams.alternates {
    [] -> []
    _alternates -> [
      #(
        "seam",
        tool.enum_property(
          list.map(offered(seams), fn(offer) { seam_name(offer.seam) }),
          "which seam to judge and run this program under; default `"
            <> seam_name(seams.default.seam)
            <> "`",
        ),
      ),
    ]
  }
}

/// The model-facing description: what to write, which seams this host
/// serves and what each may import, the public types of every admitted
/// module, what is serviced, and what comes back when a program is refused.
///
/// Every list here is read off the seam rather than copied, so the
/// sentence the model is charged for on every request cannot drift from
/// the policy the program is judged against.
///
/// ## The size decision, since a description is a cache prefix
///
/// Tool bytes render *before* the system prompt and are the byte prefix
/// of the provider's cached region, so a word added here is paid on every
/// request of every strand for the life of the session. Two seams could
/// therefore have been handled by naming the seams and leaving both
/// import lists to the rejection — the model guesses, is refused in band
/// by a pure vetting pass, and repairs. That was rejected. The wrong
/// guess costs a whole submission: a provider round trip and several
/// hundred *output* tokens to write a program against an import surface
/// the model was never shown, and the description is the only place it
/// could have learned that surface before writing. Cached prefix bytes
/// are the cheapest tokens in the ledger and generated tokens the
/// dearest, so paying the prefix once beats paying a rewrite per
/// unfamiliar program.
///
/// The default server's two modes admit the same imports and serviced
/// capabilities, so their common list is stated once. If an installed host
/// offers different modes, shared imports are still stated once and each
/// mode names only what it adds. Both forms derive from the live offers.
///
/// The generated prelude contributes an index and public types. A model
/// reads complete function declarations on demand through `fs_read` at
/// `cap://<module>`. Both paths use the host's offered-seam allowlists.
///
/// ## Examples
///
/// ```gleam
/// // string.contains(codemode.description(mode), "cap/report")
/// // string.contains(codemode.description(mode), "### cap/proc")
/// ```
///
pub fn description(mode: CodeMode) -> String {
  "Run a Gleam program in a jailed satellite; only its returned result "
  <> "enters the conversation. Use it for any batch of "
  <> batch_kinds(mode.seams)
  <> " you can list now, including the first round "
  <> "of an investigation: one program runs every probe and returns every "
  <> "result. Judge between programs, not between commands. "
  <> "Write `pub fn main() -> report.Outcome`, returning `report.text(...)` "
  <> "or `report.value(...)`. Filter internally; return relevant facts, "
  <> "paths and failures. Supply exactly one of `program` (inline source) "
  <> "or `program_path` (a source file loaded once after read authorization). "
  <> gleam_guidance(mode.seams)
  <> composition_guidance(mode.seams)
  <> notes_guidance(mode.seams)
  <> attention_guidance(mode.seams)
  <> infer_guidance(mode.seams)
  <> evolution_guidance(mode.seams)
  <> lsp_sql_guidance(mode.seams)
  <> seams_text(mode.seams)
  <> async_text(mode.background, mode.seams)
  <> recipes_text(mode.seams)
  <> " Compile errors and refusals include diagnostics. Warnings fail the "
  <> "build, except that when the only diagnostics are unused imports, "
  <> "arguments or bindings the harness removes or underscores them, builds "
  <> "once more, and lists each edit in the result; an underscored `let` or "
  <> "`use` binding usually means the program forgot to use a value. Use "
  <> "qualified stdlib functions (string.contains, int.to_string) rather than "
  <> "writing replacement helpers. On a compile failure, repair the named "
  <> "lines and keep the rest. If a program fails at runtime, fix it and run "
  <> "it again; do not move its remaining probes to other tools. "
  <> signatures_text(mode.seams)
}

// What the opening sentence offers, read off the modules the seams admit.
//
// The sentence used to promise reads, searches and git/gh queries to every
// host, so a seam admitting only `cap/search` was told to run commands that
// `cap/proc` would service and its vetting refuses. Each phrase is now
// present exactly when some offer can import the module that does the work,
// in the order the sentence always had, so a host admitting all three reads
// the sentence it read before. A host admitting none of them is offered
// computation, which is all it can do.
/// Names the kinds of probe the admitted capability modules can run.
fn batch_kinds(seams: Seams) -> String {
  let admits = fn(module: String) {
    list.any(offered(seams), fn(offer) {
      list.contains(offer.allowed_imports, module)
    })
  }
  let kinds =
    list.filter_map(
      [
        #("cap/fs", "reads"),
        #("cap/search", "searches"),
        #("cap/proc", "git/gh queries or checks"),
      ],
      fn(kind) {
        case admits(kind.0) {
          True -> Ok(kind.1)
          False -> Error(Nil)
        }
      },
    )

  // A seam admitting none of the three can only compute.
  case kinds {
    [] -> "computations"
    _kinds -> string.join(kinds, ", ")
  }
}

// The Gleam habits a program borrowed from another language breaks on, in
// the description because the compiler's own messages teach them one failed
// build at a time: on one search-only host, a stdlib module never imported,
// a function from another language, and a field read off a `Result` were
// most of the failed builds. The first sentence is always true; each name
// correction is stated only for a stdlib module some offer admits, so the
// advice never sends a program to an import its vetting refuses.
/// Reminds the model that the program is Gleam, with the stdlib names models
/// guess wrong for the modules the seams admit.
fn gleam_guidance(seams: Seams) -> String {
  let admits = fn(module: String) {
    list.any(offered(seams), fn(offer) {
      list.contains(offer.allowed_imports, module)
    })
  }
  let corrections =
    list.filter_map(
      [
        #(
          "gleam/string",
          "`string.join(items, sep)`, not `list.join`; `string.trim`, not `strip`",
        ),
        #("gleam/int", "`int.to_string`, not `string.from_int`"),
        #("gleam/list", "`list.each`, not `for_each`"),
      ],
      fn(correction) {
        case admits(correction.0) {
          True -> Ok(correction.1)
          False -> Error(Nil)
        }
      },
    )
  "This is Gleam: import each stdlib module you use, one `import` line per "
  <> "module; match on a `Result` with `case` (`Ok(x) -> ...`, `Error(e) -> "
  <> "...`) rather than reading a field off it; join strings with `<>`, "
  <> "there is no `+` on strings; group with `{ }`, not parentheses; use "
  <> "`case`, there is no `if`; no semicolons."
  <> case corrections {
    [] -> " "
    _corrections ->
      " Names models guess wrong: " <> string.join(corrections, "; ") <> ". "
  }
}

/// What a model needs to write a program for these seams, without the pipeline's own
/// terms: the language's rules and the modules with their public types. It is for a
/// host that runs programs through a tool of its own, and `module_text` has the rest
/// of a module.
///
/// ## Examples
///
/// ```gleam
/// // string.contains(codemode.writing(seams), "### cap/fs")
/// ```
///
pub fn writing(seams: Seams) -> String {
  list.map(offered(seams), fn(offer) {
    seam_surface(offer, offer.allowed_imports)
  })
  |> string.join("\n")
  |> string.append(gleam_guidance(seams) <> "\n\n", _)
}

/// The full text of one module that these seams admit, with its functions. An error
/// names the modules there are.
///
/// ## Examples
///
/// ```gleam
/// // codemode.module_text(seams, "cap/fs")
/// ```
///
pub fn module_text(seams: Seams, module: String) -> Result(String, String) {
  let readable = readable_surfaces(seams)
  list.key_find(readable, module)
  |> result.map_error(fn(_missing) {
    "there is no module `" <> module <> "`. There are:\n" <> cap_index(readable)
  })
}

// State the combined surface only when one installed offer actually admits
// both halves. Explicit effect-only hosts must never promise child custody.
/// Generates description guidance about combining workspace and orchestration capabilities.
fn composition_guidance(seams: Seams) -> String {
  case
    list.any(offered(seams), fn(offer) {
      list.contains(offer.allowed_imports, "cap/fs")
      && list.contains(offer.allowed_imports, "cap/strand")
    })
  {
    True ->
      "You can combine workspace effects and child operations in one program; "
      <> "omitting `seam` uses the default offer. "
    False -> ""
  }
}

// Governed evolution has no direct tools, so this sentence is the only place a
// model learns it exists. It is stated only for an offer that admits the module.
/// Generates description guidance about evolutionary candidate tools.
fn evolution_guidance(seams: Seams) -> String {
  case
    list.any(offered(seams), fn(offer) {
      list.contains(offer.allowed_imports, "cap/evolution")
    })
  {
    True ->
      "Evolution (propose, test, then call operator-selected candidates) is only reachable through `cap/evolution`; read cap://evolution. "
    False -> ""
  }
}

// A finite capture is a separate admission from native point queries.
// Advertise SQL only when the same offer can import and collect its facts.
/// Generates description guidance about SQL queries over language server captures.
fn lsp_sql_guidance(seams: Seams) -> String {
  case
    list.any(offered(seams), fn(offer) {
      list.contains(offer.allowed_imports, "cap/lsp_sql")
      && list.contains(offer.serviced_caps, "lsp.snapshot")
    })
  {
    True ->
      "On a seam offering `cap/lsp_sql`, use lsp_sql.plan(outlines, targets) to infer the configured server and project root from explicit workspace-relative files, including worktree prefixes. Capture the bounded observation once, then query locally; SQL file columns are path, never file. Read cap://lsp_sql for the schema and examples. "
    False -> ""
  }
}

/// Generates description prose describing background execution lifecycle and endpoints.
fn async_text(background: Option(Background), seams: Seams) -> String {
  case background {
    None -> ""
    Some(_) ->
      " A background launch is admitted while readiness is `preparing`; "
      <> "check for `ready` and its endpoints before send. A send sequence "
      <> "confirms admission, not callback completion. Check exposes only "
      <> "the latest volatile progress. Background lifetimes may overlap "
      <> "and retain their original idle and wall limits."
      <> case
        list.any(offered(seams), fn(offer) {
          list.contains(offer.allowed_imports, "cap/execution")
        })
      {
        True ->
          " Background launches service execution.ready, execution.receive, "
          <> "execution.receive_enveloped, execution.progress, and "
          <> "execution.delivery."
        False -> ""
      }
      <> case
        list.any(offered(seams), fn(offer) {
          list.contains(offer.allowed_imports, "cap/workflow")
        })
      {
        True ->
          " workflow.step is serviced only inside a background execution; "
          <> "a synchronous call has no workflow custody."
        False -> ""
      }
  }
}

// The legend the signature blocks need and cannot carry themselves.
//
// Two sentences, about 60 tokens, paid once per description rather than
// per module. The label sentence is the one that earns its place: the
// package interface carries a parameter's *label* and not its name,
// because the label is the whole of what a caller may write, so an
// unlabelled parameter has nothing to render but its type. Told that,
// a reader knows `read(String)` takes one positional argument; not told
// it, the most natural reading of a bare `String` is a parameter whose
// name was omitted, and the call it writes next is the labelled form the
// compiler rejects. Sixty tokens against a wasted submission is the same
// trade the import lists already won.
const signature_legend =
  "Each importable module is indexed here with its public types. A field or parameter written `label: Type` is labelled; a bare type is positional. Read `cap://<module>` with `fs_read` for its full function signatures, constants, and documentation, or `cap://` for the module index."

// The description keeps the module index and public types; a virtual read
// returns full function declarations only for modules the host admits.
//
// Names and record shapes must be visible before a program is written. A
// guessed field name can waste a compile even if the model knows which
// function to call. Full signatures are larger and can be read with one
// `fs_read` when needed, outside the cached provider prefix. The generated
// `type_surfaces` entries are prefixes of the full `surfaces` entries, so
// discovery extends rather than contradicts the description.
/// Formats public type surfaces and signatures across offered seams.
fn signatures_text(seams: Seams) -> String {
  case list.filter(signature_sections(seams), fn(section) { section.1 != "" }) {
    [] -> ""
    sections ->
      "\n\n"
      <> signature_legend
      <> "\n\n"
      <> string.join(list.map(sections, render_section), "\n")
  }
}

fn render_section(section: #(String, String)) -> String {
  case section.0 {
    "" -> section.1
    heading -> heading <> "\n\n" <> section.1
  }
}

// The same split the import lists take, applied to the same lists: the
// modules every offered seam allows are rendered once, and each seam
// renders only what it adds. The default server shares the whole shipped
// capability surface between its two modes.
//
// A single-seam host renders one unheaded block, so its description is
// the description it rendered before, with the surfaces appended and no
// word anywhere about a seam it cannot choose.
/// Divides type signatures into shared and seam-specific sections.
fn signature_sections(seams: Seams) -> List(#(String, String)) {
  let seams =
    Seams(
      default: admitted_lsp_notes(seams.default),
      alternates: list.map(seams.alternates, admitted_lsp_notes),
    )

  // Group signatures into shared or per-seam sections.
  case seams.alternates {
    [] -> [#("", seam_surface(seams.default, seams.default.allowed_imports))]
    _alternates -> {
      let offers = offered(seams)
      let shared = shared_imports(offers)
      let shared_extra = shared_extra_surfaces(offers)
      let added =
        list.map(offers, fn(offer) {
          let own =
            list.filter(offer.allowed_imports, fn(module) {
              !list.contains(shared, module)
            })
          let own_extra =
            list.filter(offer.extra_surfaces, fn(surface) {
              !list.contains(shared_extra, surface)
            })
          #(
            "## Only on the `" <> seam_name(offer.seam) <> "` seam",
            seam_surface(SeamOffer(..offer, extra_surfaces: own_extra), own),
          )
        })
      [
        #(
          "## On every seam",
          string.join(
            [
              type_surface_text(shared),
              ..list.map(shared_extra, extra_surface_text)
            ],
            "\n",
          ),
        ),
        ..added
      ]
    }
  }
}

// Supplements cannot introduce their committed module on a closed seam.
// Generated façades retain their existing independent discovery contract.
/// Filters extra surfaces on an offer to retain only admitted modules.
fn admitted_lsp_notes(offer: SeamOffer) -> SeamOffer {
  SeamOffer(
    ..offer,
    extra_surfaces: list.filter(offer.extra_surfaces, fn(block) {
      case surface_module(block) {
        Ok("cap/lsp") -> list.contains(offer.allowed_imports, "cap/lsp")
        Ok(_module) -> True
        Error(Nil) -> True
      }
    }),
  )
}

// Host-generated modules may be offered on both modes. Render the common
// surface once; a surface present on only one mode stays under that mode.
/// Identifies extra surface blocks shared across all offered seams.
fn shared_extra_surfaces(offers: List(SeamOffer)) -> List(String) {
  case offers {
    [] -> []
    [first, ..rest] ->
      list.filter(first.extra_surfaces, fn(surface) {
        list.all(rest, fn(offer) {
          list.contains(offer.extra_surfaces, surface)
        })
      })
  }
}

// One seam's indexed surface: public types for committed modules and a
// short entry for each host-generated module. `cap://` returns full blocks.
//
// Host-generated blocks follow the committed prelude. A block shared by
// all installed modes is rendered once, and a mode-specific block stays
// under that mode.
/// Renders the prelude and extra surface blocks for a single seam.
fn seam_surface(offer: SeamOffer, modules: List(String)) -> String {
  [
    type_surface_text(modules),
    ..list.map(offer.extra_surfaces, extra_surface_text)
  ]
  |> list.filter(fn(block) { block != "" })
  |> string.join("\n")
}

// The prelude blocks for exactly the modules in `allowed`, in the
// generated artifact's own (sorted) order.
//
// The filter runs the allowlist over the artifact rather than the
// artifact over the allowlist, and that direction is the security-
// relevant one. `cap/runtime` — the satellite's trusted boot runtime — is
// never admitted by a program mode. Rendering the artifact and
// trusting it to be filtered elsewhere would put a module vetting
// rejects into the description, which is a lie of the same class as
// classifying a submission by reading its imports. The stdlib modules on
// the allowlist have no block here and simply do not match.
fn type_surface_text(allowed: List(String)) -> String {
  prelude.type_surfaces
  |> list.filter(fn(entry) { list.contains(allowed, entry.0) })
  |> list.map(fn(entry) { entry.1 })
  |> string.join("\n")
}

// Native profile notes supplement an existing module rather than creating
// another API heading. Keep every note visible; façade summaries stay short.
/// Formats an extra surface block for display in the tool description.
fn extra_surface_text(block: String) -> String {
  case surface_module(block) {
    Ok("cap/lsp") -> supplemental_body(block)
    Ok(_module) -> index_entry(block)
    Error(Nil) -> ""
  }
}

fn supplemental_body(block: String) -> String {
  case string.split_once(block, on: "\n") {
    Ok(#(_heading, body)) -> string.trim(body) <> "\n"
    Error(Nil) -> ""
  }
}

// Host-generated façades carry no separate type section. Their heading and
// first sentence are enough to tell a program when to read the full block.
fn index_entry(block: String) -> String {
  case surface_module(block) {
    Ok(module) -> "### " <> module <> "\n" <> first_sentence(block) <> "\n"
    Error(Nil) -> ""
  }
}

/// The `cap://` namespace for code-mode module discovery.
///
/// `cap://` lists only modules admitted by a seam this host offers.
/// `cap://fs`, for example, returns the full public surface of `cap/fs`.
/// The same offered-seam allowlists filter the tool description and this
/// resolver, so discovery cannot advertise a module the host will reject.
///
/// ## Examples
///
/// ```gleam
/// // fs.read_tool_with([codemode.cap_scheme(mode)])
/// ```
///
pub fn cap_scheme(mode: CodeMode) -> fs.Scheme {
  let seams = mode.seams
  fs.Scheme(
    name: "cap",
    summary: "`cap://<module>` reads a code-mode module's full public API "
      <> "(`cap://fs`); `cap://` lists importable modules.",
    read: fn(_ctx, reference) { read_cap(seams, reference) },
  )
}

/// Handles virtual `cap://` reads for capability preludes and module indexes.
fn read_cap(
  seams: Seams,
  reference: String,
) -> Result(String, fs.SchemeRefusal) {
  let readable = readable_surfaces(seams)

  // Return index on empty reference or look up specific module surface.
  case string.is_empty(reference) {
    True -> Ok(cap_index(readable))
    False -> {
      let module = "cap/" <> reference
      readable
      |> list.key_find(module)
      |> result.map_error(fn(_missing) {
        fs.NotFound(what: "prelude module `" <> module <> "`")
      })
    }
  }
}

// The read side starts from the same offered-seam allowlists as the
// description. The committed block stays whole; generated MCP façades are
// keyed by their own heading and offered only on admitted seams.
/// Assembles the list of readable capability module surfaces across offered seams.
fn readable_surfaces(seams: Seams) -> List(#(String, String)) {
  let offers = offered(seams)
  let committed =
    prelude.surfaces
    |> list.filter(fn(entry) {
      list.any(offers, fn(offer) {
        list.contains(offer.allowed_imports, entry.0)
      })
    })
  let generated =
    offers
    |> list.flat_map(fn(offer) { admitted_lsp_notes(offer).extra_surfaces })
    |> list.filter_map(fn(block) {
      surface_module(block) |> result.map(fn(name) { #(name, block) })
    })
  let generated = list.unique(generated)
  let supplemented =
    list.map(committed, fn(entry) {
      // Attach supplemental notes to matching prelude modules.
      case entry.0 {
        "cap/lsp" -> {
          let notes =
            generated
            |> list.filter(fn(extra) { extra.0 == "cap/lsp" })
            |> list.map(fn(extra) { supplemental_body(extra.1) })
          #(entry.0, string.join([entry.1, ..notes], "\n"))
        }
        _module -> entry
      }
    })
  let facades = list.filter(generated, fn(entry) { entry.0 != "cap/lsp" })
  list.unique(list.append(supplemented, facades))
}

/// Formats the index of all importable capability modules.
fn cap_index(readable: List(#(String, String))) -> String {
  readable
  |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
  |> list.map(fn(entry) {
    case first_sentence(entry.1) {
      "" -> entry.0
      sentence -> entry.0 <> ": " <> sentence
    }
  })
  |> string.join("\n")
}

/// Extracts the module name from the heading of an extra surface block.
fn surface_module(block: String) -> Result(String, Nil) {
  // Read the first line of the surface block.
  let first = case string.split_once(block, on: "\n") {
    Ok(#(line, _rest)) -> line
    Error(Nil) -> block
  }

  // Check for markdown level-3 heading prefix.
  case string.starts_with(first, "### ") {
    True -> Ok(string.trim(string.drop_start(first, 4)))
    False -> Error(Nil)
  }
}

// Generator summaries can wrap across lines. Rejoin the first paragraph
// before cutting it to one sentence for a stable, compact index entry.
/// Extracts the first summary sentence of a module documentation block.
fn first_sentence(block: String) -> String {
  let paragraph =
    block
    |> string.split("\n")
    |> list.drop(1)
    |> list.drop_while(fn(line) { string.trim(line) == "" })
    |> list.take_while(fn(line) { string.trim(line) != "" })
    |> string.join(" ")

  // Extract first natural sentence or skip if paragraph starts with code.
  case
    string.starts_with(paragraph, "pub ")
    || string.starts_with(paragraph, "///")
  {
    True -> ""
    False ->
      case string.split_once(paragraph, on: ". ") {
        Ok(#(sentence, _rest)) -> sentence <> "."
        Error(Nil) -> paragraph
      }
  }
}

// One seam: the sentence this tool has always rendered.
/// Generates description text summarizing allowed imports across seams.
fn seams_text(seams: Seams) -> String {
  case seams.alternates {
    [] ->
      "Imports are restricted to: "
      <> joined(seams.default.allowed_imports)
      <> ". `@external` is refused. Capabilities serviced today: "
      <> joined(seams.default.serviced_caps)
      <> "; the other `cap/*` modules compile but answer unsupported_cap."
    _alternates -> many_seams_text(seams)
  }
}

// More than one: name them, say which is the default, and state the
// shared import subset once instead of twice.
/// Generates import and capability descriptions when multiple seams are offered.
fn many_seams_text(seams: Seams) -> String {
  let offers = offered(seams)

  // Check whether all offered seams admit identical imports and capabilities.
  case same_offers(offers) {
    True ->
      "Workspace and orchestration admit the same imports and capabilities; "
      <> "`seam` defaults to `"
      <> seam_name(seams.default.seam)
      <> "`. Imports are restricted to: "
      <> joined(seams.default.allowed_imports)
      <> ". Capabilities serviced today: "
      <> joined(seams.default.serviced_caps)
      <> ". `@external` is refused."
    False -> distinct_seams_text(seams, offers)
  }
}

/// Checks whether all offered seams share identical allowed imports and caps.
fn same_offers(offers: List(SeamOffer)) -> Bool {
  case offers {
    [] -> False
    [first, ..rest] ->
      list.all(rest, fn(offer) {
        offer.allowed_imports == first.allowed_imports
        && offer.serviced_caps == first.serviced_caps
        && offer.extra_surfaces == first.extra_surfaces
      })
  }
}

/// Formats distinct import and capability clauses for each differing seam.
fn distinct_seams_text(seams: Seams, offers: List(SeamOffer)) -> String {
  let shared = shared_imports(offers)
  let clauses =
    offers
    |> list.map(fn(offer) { seam_clause(offer, shared) })
    |> string.join(" ")
  int.to_string(list.length(offers))
  <> " seams, named by `seam` and defaulting to `"
  <> seam_name(seams.default.seam)
  <> "`; a program is judged against exactly the one it names. "
  <> clauses
  <> case shared {
    [] -> ""
    modules -> " Every seam also allows: " <> joined(modules) <> "."
  }
  <> " `@external` is refused, and the `cap/*` modules the named seam "
  <> "does not service compile but answer unsupported_cap."
}

/// Formats the import and capability clause for a single seam.
fn seam_clause(offer: SeamOffer, shared: List(String)) -> String {
  "`"
  <> seam_name(offer.seam)
  <> "` adds imports: "
  <> joined(
    list.filter(offer.allowed_imports, fn(module) {
      !list.contains(shared, module)
    }),
  )
  <> "; capabilities serviced: "
  <> joined(offer.serviced_caps)
  <> "."
}

// The modules every offered seam allows. Derived rather than declared:
// the seams' pure standard-library subset is the same list today, and a
// description that asserted so would be a claim nothing checks.
/// Finds import modules permitted across all offered seams.
fn shared_imports(offers: List(SeamOffer)) -> List(String) {
  case offers {
    [] -> []
    [first, ..rest] ->
      list.filter(first.allowed_imports, fn(module) {
        list.all(rest, fn(offer) {
          list.contains(offer.allowed_imports, module)
        })
      })
  }
}

fn joined(names: List(String)) -> String {
  string.join(list.sort(names, string.compare), ", ")
}

/// What a code-mode execution needs of the session base: the workspace
/// writable, since the hermetic build root and the cap-channel handles
/// live under it.
///
/// The toolchain the build and the node need is outside the workspace and
/// is deliberately not stated here. This value states no readable reach
/// at all, because under `protocol-change/020` the regions a jail may
/// read are named by the session base and asked for by the pipeline's own
/// clearances (`codemode/build.build_requirements`,
/// `codemode/launch.node_requirements`). A `["/"]` here would name a root
/// no base carries, and it would be a claim this tool never uses.
///
/// Declarative only. This tool clears nothing through `Ctx.clear_call`:
/// the build and the node are cleared inside the pipeline, each against
/// its own far narrower requirements, and each refused in band when the
/// session base cannot cover them.
///
/// ## Examples
///
/// ```gleam
/// // codemode.requirements("/work").writable_roots == ["/work"]
/// ```
///
pub fn requirements(workspace: String) -> SandboxPolicy {
  let base = policy.workspace_default(workspace)
  policy.SandboxPolicy(..base, readable_roots: [], env_allow: [])
}

/// Top-level tool handler dispatching between synchronous runs and asynchronous interactions.
fn run(mode: CodeMode, ctx: Ctx, args: JsonValue) -> ToolOutcome {
  use named <- tool.with_arg(tool.optional_string(args, "mode"))

  // Dispatch according to requested execution mode.
  case option.unwrap(named, "run"), mode.background {
    "run", _ -> run_program(mode, ctx, args, None)
    "launch", Some(background) -> run_program(mode, ctx, args, Some(background))
    command, Some(background) -> interact(background, ctx, args, command)
    _, None -> tool.failure("this host does not serve asynchronous code mode")
  }
}

/// Dispatches interaction commands to an ongoing background execution.
fn interact(
  background: Background,
  ctx: Ctx,
  args: JsonValue,
  command: String,
) -> ToolOutcome {
  use handle <- tool.with_arg(tool.required_string(args, "handle"))
  use within <- tool.with_arg(tool.optional_int(args, "within_ms"))

  // Parse background interaction action from command and arguments.
  use action <- tool.with_arg(case command {
    "check" -> Ok(Check)
    "join" -> Ok(Join)
    "cancel" -> Ok(Cancel)
    "send" -> {
      use value <- result.try(tool.optional_value(args, "value"))

      // Validate payload value for send.
      case value {
        None -> Error("send requires value")
        Some(value) -> {
          use endpoint <- result.try(tool.optional_string(args, "endpoint"))

          // Target default or specific endpoint.
          case endpoint {
            None -> Ok(Send(value))
            Some(endpoint) -> Ok(SendTo(endpoint, value))
          }
        }
      }
    }
    _ -> Error("unknown code_mode mode")
  })

  async_outcome(background.interact(
    ctx.strand,
    handle,
    action,
    option.unwrap(within, 30_000),
  ))
}

fn async_outcome(answer: Result(JsonValue, String)) -> ToolOutcome {
  case answer {
    Error(reason) -> tool.failure(reason)
    Ok(value) -> tool.success(json.to_string(value)) |> tool.with_details(value)
  }
}

/// Compiles, executes, and renders the result of a submitted Gleam program.
fn run_program(
  mode: CodeMode,
  ctx: Ctx,
  args: JsonValue,
  background: Option(Background),
) -> ToolOutcome {
  use input <- tool.with_arg(source_input(args))
  use within_ms <- tool.with_arg(tool.optional_int(args, "within_ms"))
  use named <- tool.with_arg(tool.optional_string(args, "seam"))
  use offer <- tool.with_arg(chosen_seam(mode.seams, named))
  use ctx <- tool.or_outcome(
    permissions.authorize_native(ctx, args),
    fn(outcome) { outcome },
  )

  // File reads share the native filesystem boundary. Only the loaded text
  // crosses the execution seam, so approval retries cannot change source.
  use program <- tool.or_outcome(load_source(ctx, input), fn(outcome) {
    outcome
  })
  let asked = request(mode, ctx, program, within_ms, on: offer.seam)

  // Launch as a background job or execute synchronously. Both travel through
  // `mode.submit` — the one closure that holds the host's configuration —
  // so the choice here is only which submission the caller asked for.
  case background {
    None -> render(ctx, offer, program, once_more_if_approved(mode, ctx, asked))
    Some(_) ->
      case mode.submit(Launch(asked)) {
        // The dispatcher promised `Launch` answers `Admitted`; anything
        // else is the host breaking the seam contract, and the caller
        // should see that break named rather than an empty handle.
        Admitted(admission) -> async_outcome(admission)
        Synchronous(_) ->
          async_outcome(Error("launch answered with a synchronous run"))
      }
  }
}

/// Validates that exactly one source input (`program` or `program_path`) was provided.
fn source_input(args: JsonValue) -> Result(SourceInput, String) {
  use program <- result.try(tool.optional_value(args, "program"))
  use path <- result.try(tool.optional_value(args, "program_path"))

  // Ensure mutual exclusivity between inline program and program_path.
  case program, path {
    Some(_), Some(_) ->
      Error("supply exactly one of `program` or `program_path`, not both")
    None, None ->
      Error("exactly one of `program` or `program_path` is required")
    Some(json.String(source)), None ->
      nonblank_source(source, "program") |> result.map(InlineSource)
    None, Some(json.String(path)) ->
      nonblank_source(path, "program_path") |> result.map(FileSource)
    Some(_), None -> Error("`program` must be a string")
    None, Some(_) -> Error("`program_path` must be a string")
  }
}

fn nonblank_source(source: String, field: String) -> Result(String, String) {
  case string.trim(source) {
    "" -> Error("`" <> field <> "` must not be empty")
    _ -> Ok(source)
  }
}

/// Loads source code from inline arguments or a workspace file path.
fn load_source(ctx: Ctx, input: SourceInput) -> Result(String, ToolOutcome) {
  // Load inline source or read file from disk.
  case input {
    InlineSource(source) -> Ok(source)
    FileSource(path) -> {
      use source <- result.try(fs.read_text(ctx, path))
      nonblank_source(source, "program_path file")
      |> result.map_error(tool.failure)
    }
  }
}

// One execution, and — if a policy refusal stopped it and a human said
// yes — exactly one more under what they granted.
//
// **Once, for the whole execution, and not per clearance.** A code-mode
// program makes many clearances and a satellite services them while it is
// alive, so raising per clearance would park inside a live node: the
// program's own call times out long before a person answers, the pooled
// wall deadline runs down while they think, and the node holds one
// outstanding effect the whole time. Worse for consent — the human would
// be asked about a `cap_call` that appears nowhere in what the client
// rendered, because an approval binds to the *tool call's* arguments
// (#65) and those arguments are the program. Asking once, about the whole
// submission, makes the consent unit the thing that was actually shown.
//
// `RunRefused` is the only refusal offered, and it is offered before any
// capability call was serviced: the re-execution therefore repeats no
// effect, which matters because `code_mode` is `replay: tool.Never` and a
// program's effects have nothing to reconcile onto. A build refusal names
// itself in the result and raises nothing (`PolicyRefusal`), and a
// capability call refused *inside* a running program stays the program's
// business — the seam it is refused through hands it the reason, and a
// harness that re-ran the whole submission to widen call number seven
// would be replaying calls one through six.
//
// The retry is not a loop. A second refusal — of the same want or of a
// new one — settles in band, which is design §5.3's "one re-execution
// under the widened policy" read literally.
/// Executes a request, retrying once if a policy escalation is granted by the operator.
fn once_more_if_approved(
  mode: CodeMode,
  ctx: Ctx,
  asked: Request,
) -> Execution {
  let execution = synchronous_result(mode.submit(Run(asked)))

  // Only a refused run is eligible for the one operator-approved retry.
  case execution.refusal {
    NothingRefused -> execution
    RunRefused(denial:, deadline_ms:) ->
      case ctx.raise_refusal(tool.RaisedRefusal(denial:, deadline_ms:)) {
        tool.Settle -> execution

        // Keep the grants already approved for this call and append the new ones.
        tool.Resume(grants:) ->
          mode.submit(Run(
            Request(..asked, grants: list.append(asked.grants, grants)),
          ))
          |> synchronous_result
      }
  }
}

/// Extracts a run result and reports a host that violated the submission contract.
fn synchronous_result(answer: SubmissionResult) -> Execution {
  case answer {
    Synchronous(execution) -> execution

    // No enforcement report can be inferred from an incorrectly paired answer.
    Admitted(_) -> {
      let reason =
        "code-mode seam contract: run answered with a background admission"
      Execution(
        result: CompileFailed(WorkspaceSetupFailed(reason:)),
        enforcement: Enforcement(
          build: Unreported(reason:),
          node: Unreported(reason:),
        ),
        refusal: NothingRefused,
        calls: call_record.empty(),
        edits: [],
        last_failure: None,
      )
    }
  }
}

// The seam a call is judged under: the one it named, when this host
// serves it, and the host's default when it named none. An unserved seam
// and an unknown name answer the same way and say what is on offer —
// there is nothing to gain by telling a model that a seam it cannot use
// exists somewhere, and nothing but harm in judging its program against
// an allowlist it did not ask for.
/// Resolves the requested seam name to a supported SeamOffer.
fn chosen_seam(
  seams: Seams,
  named: Option(String),
) -> Result(SeamOffer, String) {
  case named {
    option.None -> Ok(seams.default)
    option.Some(name) ->
      offered(seams)
      |> list.find(fn(offer) { seam_name(offer.seam) == name })
      |> result.map_error(fn(_missing) {
        "`seam` must be one of: "
        <> joined(list.map(offered(seams), fn(offer) { seam_name(offer.seam) }))
      })
  }
}

/// The request one call sends across the seam: the submitted program,
/// the resolved seam and the clamped budget, and otherwise nothing the
/// model supplied.
///
/// ## Examples
///
/// ```gleam
/// // codemode.request(mode, ctx, source, None, on: seam).op_id == ctx.op_id
/// ```
///
pub fn request(
  mode: CodeMode,
  ctx: Ctx,
  source: String,
  within_ms: Option(Int),
  on seam: Seam,
) -> Request {
  Request(
    source:,
    seam:,
    strand: ctx.strand,
    op_id: ctx.op_id,
    step_id: ctx.step_id,
    source_index: ctx.source_index,
    workspace: ctx.workspace,
    base_policy: ctx.base_policy,
    directory_access: ctx.directory_access,
    demand: ctx.demand,
    env: ctx.env,
    grants: ctx.grants,
    observe_output: ctx.observe_output,
    within_ms: int.clamp(
      option.unwrap(within_ms, mode.default_within_ms),
      min: 1,
      max: mode.max_within_ms,
    ),
  )
}

/// Renders a durable asynchronous result without retaining a tool context.
///
/// ## Examples
///
/// ```gleam
/// // codemode.execution_value(execution)
/// ```
pub fn execution_value(execution: Execution) -> JsonValue {
  // Encode execution result into structured JSON fields.
  let fields = case execution.result {
    Ran(Completed(value), manifest_hash) -> [
      #("status", json.String("completed")),
      #("value", value_json(value)),
      #("manifest_hash", json.String(manifest_hash)),
    ]
    Ran(Errored(message, details), manifest_hash) -> [
      #("status", json.String("errored")),
      #("message", json.String(message)),
      #("details", value_json(details)),
      #("manifest_hash", json.String(manifest_hash)),
    ]
    VetRejected(rejections) -> [
      #("status", json.String("vetting_rejected")),
      #("rejections", json.Array(list.map(rejections, rejection_json))),
    ]
    CompileFailed(failure) -> [
      #("status", json.String("compile_failed")),
      #("failure", json.String(string.inspect(failure))),
    ]
    RunFailed(failure) -> [
      #("status", json.String("run_failed")),
      #("failure", json.String(string.inspect(failure))),
    ]
  }

  json.Object([
    #("enforcement", enforcement_json(execution.enforcement)),
    ..list.append(edits_fields(execution), fields)
  ])
}

// The `edits` detail, present only when the harness changed the program.
fn edits_fields(execution: Execution) -> List(#(String, JsonValue)) {
  case execution.edits {
    [] -> []
    edits -> [#("edits", json.Array(list.map(edits, json.String)))]
  }
}

// The edit lines as text after the line they follow, or nothing.
fn edits_suffix(execution: Execution) -> String {
  case execution.edits {
    [] -> ""
    edits -> "\n" <> string.join(edits, "\n")
  }
}

// The same lines on a failure, with the sentence that explains the line
// numbers beside them: the compiler counted lines in the program after the
// edits, not in the one submitted.
/// Formats a diagnostic note if compiler warning edits were applied and discarded.
fn failed_edits_suffix(execution: Execution) -> String {
  case execution.edits {
    [] -> ""
    _edits ->
      edits_suffix(execution)
      <> "\nthe line numbers in the diagnostics are for the program after "
      <> "these removals"
  }
}

// --- rendering the execution ----------------------------------------------

// One `ToolOutcome` per execution, never a stream. `execute` is one
// synchronous pipeline with one settlement, and the point of code mode is
// that the steps inside it stay inside it — a stream of intermediates
// would put back exactly the context traffic the feature removes.
/// Translates an Execution outcome into a final ToolOutcome.
fn render(
  ctx: Ctx,
  offer: SeamOffer,
  source: String,
  execution: Execution,
) -> ToolOutcome {
  case execution.result {
    VetRejected(rejections:) -> vet_outcome(offer, source, rejections)
    CompileFailed(failure:) -> compile_outcome(ctx, offer, execution, failure)
    RunFailed(failure:) -> run_failed_outcome(execution, failure)
    Ran(outcome:, manifest_hash:) ->
      ran_outcome(ctx, offer, execution, outcome, manifest_hash)
  }
}

// A rejection is a repair brief: every violation in one pass, each with
// its rule, its offending construct and its offset, and the allowlist it
// was judged against so the fix does not need a second round trip.
//
// The seam is named unconditionally, in the heading and in the details,
// because a model that asked for one seam and reads a refusal that could
// have come from either has no way to tell a program it must repair from
// a submission it must re-aim. Thirty bytes, on a path that is already a
// failure, buys that.
/// Formats vetting rule violations into a structured refusal outcome.
fn vet_outcome(
  offer: SeamOffer,
  source: String,
  rejections: List(Rejection),
) -> ToolOutcome {
  let judged =
    "the program was refused before it ran, judged against the `"
    <> seam_name(offer.seam)
    <> "` seam; "

  // Format rejection count heading.
  let heading = case list.length(rejections) {
    1 -> judged <> "one rule was broken:"
    count -> judged <> int.to_string(count) <> " rules were broken:"
  }

  let body =
    [
      [heading],
      list.map(rejections, fn(rejection) { rejection_text(rejection, source) }),
      case list.any(rejections, is_import_rejection) {
        False -> []
        True -> [
          "the imports a program may use on the `"
          <> seam_name(offer.seam)
          <> "` seam are: "
          <> joined(offer.allowed_imports),
        ]
      },
      ["fix the program and submit it again."],
    ]
    |> list.flatten
    |> string.join("\n")
  tool.failure(body)
  |> tool.with_details(
    json.Object([
      #("status", json.String("vetting_rejected")),
      #("seam", json.String(seam_name(offer.seam))),
      #("rejections", json.Array(list.map(rejections, rejection_json))),
      #(
        "allowed_imports",
        json.Array(
          list.sort(offer.allowed_imports, string.compare)
          |> list.map(json.String),
        ),
      ),
    ]),
  )
}

fn is_import_rejection(rejection: Rejection) -> Bool {
  rejection.rule == ImportNotAllowed
}

/// Formats a single vetting rejection into explanatory text.
fn rejection_text(rejection: Rejection, source: String) -> String {
  "- "
  <> rule_text(rejection.rule)
  <> ": "
  <> rejection.detail
  <> location_text(rejection.location)
  <> source_excerpt(source, rejection.location)
}

/// Returns the descriptive rule summary for a vetting Rule.
fn rule_text(rule: Rule) -> String {
  case rule {
    NoForeignInterface -> "foreign interface"
    ImportNotAllowed -> "import not allowed"
    Unparseable -> "does not parse"
  }
}

/// Formats a source location into human-readable line and column text.
fn location_text(location: Location) -> String {
  case location {
    SourceSpan(start:, end:) ->
      " [bytes " <> int.to_string(start) <> "-" <> int.to_string(end) <> "]"
    SourcePoint(byte_offset:) -> " [byte " <> int.to_string(byte_offset) <> "]"
    Unlocated -> ""
  }
}

// The byte offset remains the machine coordinate; the excerpt translates it
// against the submitted text, never generated compiler scaffolding. Invalid or
// non-UTF-8-boundary offsets retain the original diagnostic without inventing a
// location. EOF is a valid point, including the empty line after a final newline.
/// Extracts a snippet of source code around a location for error reporting.
fn source_excerpt(source: String, location: Location) -> String {
  case location {
    SourceSpan(start:, end: _) -> point_excerpt(source, start)
    SourcePoint(byte_offset:) -> point_excerpt(source, byte_offset)
    Unlocated -> ""
  }
}

/// Extracts a line excerpt around a specific byte offset in source.
fn point_excerpt(source: String, offset: Int) -> String {
  let bytes = <<source:utf8>>

  // Split bytes at the indicated offset to extract prefix and suffix.
  case bytes {
    <<before:size(offset)-bytes, after:bytes>> ->
      result.try(bit_array.to_string(before), fn(before) {
        use after <- result.map(bit_array.to_string(after))
        excerpt_line(before, after)
      })
      |> result.unwrap("")
    _ -> ""
  }
}

// Keep at most 60 graphemes before the point and 60 after it. A huge one-line
// submission must not turn a syntax diagnostic into a second copy of the input.
// Columns count graphemes from one; tabs expand consistently in the displayed
// prefix and caret indentation without changing the source column or offset.
/// Formats an excerpt line with line numbers, gutter, and caret pointer.
fn excerpt_line(before: String, after: String) -> String {
  let lines = string.split(before, "\n")
  let prefix = list.last(lines) |> result.unwrap("")

  // Calculate column offsets and ellipsis bounds around excerpt point.
  let suffix = string.split(after, "\n") |> list.first |> result.unwrap("")
  let column = string.length(prefix) + 1
  let start = int.max(0, column - 1 - 60)

  // Add ellipsis if prefix was truncated.
  let leading = case start > 0 {
    True -> "..."
    False -> ""
  }

  // Add ellipsis if suffix was truncated.
  let trailing = case string.drop_start(suffix, 60) != "" {
    True -> "..."
    False -> ""
  }

  let shown_prefix =
    leading
    <> string.slice(prefix, start, 60)
    |> string.replace("\t", "    ")
  let shown_suffix =
    string.slice(suffix, 0, 60)
    |> string.replace("\t", "    ")
    |> string.replace("\r", "")
  let line = int.to_string(list.length(lines))
  let gutter = string.repeat(" ", string.length(line))

  "\n  --> submitted program:"
  <> line
  <> ":"
  <> int.to_string(column)
  <> "\n  "
  <> line
  <> " | "
  <> shown_prefix
  <> shown_suffix
  <> trailing
  <> "\n  "
  <> gutter
  <> " | "
  <> string.repeat(" ", string.length(shown_prefix))
  <> "^"
}

/// Encodes a Rejection record into structured JSON.
fn rejection_json(rejection: Rejection) -> JsonValue {
  // Encode source coordinates if present.
  let located = case rejection.location {
    SourceSpan(start:, end:) -> [
      #("start", json.Int(start)),
      #("end", json.Int(end)),
    ]
    SourcePoint(byte_offset:) -> [#("byte_offset", json.Int(byte_offset))]
    Unlocated -> []
  }

  json.Object(list.append(
    [
      #("rule", json.String(rule_key(rejection.rule))),
      #("detail", json.String(rejection.detail)),
    ],
    located,
  ))
}

/// Returns the machine-readable identifier for a vetting Rule.
fn rule_key(rule: Rule) -> String {
  case rule {
    NoForeignInterface -> "no_foreign_interface"
    ImportNotAllowed -> "import_not_allowed"
    Unparseable -> "unparseable"
  }
}

// The compiler's own diagnostics, verbatim: a type error is the cheapest
// precise signal in the whole pipeline and the model can act on it
// directly. Large diagnostics overflow to the blob store like any other
// oversized tool output (spec §3.2).
//
// When the diagnostics name a capability module, one line says which
// reference to read (`codemode_pointer`).
/// Formats compiler diagnostics and failure information into a ToolOutcome.
fn compile_outcome(
  ctx: Ctx,
  offer: SeamOffer,
  execution: Execution,
  failure: CompileFailure,
) -> ToolOutcome {
  // Extract kind and error diagnostics from the compile failure.
  let #(kind, body) = case failure {
    BuildRejected(diagnostics:) -> #(
      "build_rejected",
      "the program did not compile and did not run. Fix the diagnostics "
        <> "below:\n"
        <> diagnostics
        <> pointer_suffix(codemode_pointer.compile_modules(
        diagnostics,
        offer.allowed_imports,
      ))
        <> suggestion_suffix(codemode_pointer.suggestions(
        diagnostics,
        prelude.surfaces,
        offer.allowed_imports,
      ))
        <> suggestion_suffix(codemode_pointer.signatures(
        diagnostics,
        prelude.surfaces,
        offer.allowed_imports,
      )),
    )
    WorkspaceSetupFailed(reason:) -> #(
      "workspace_setup_failed",
      "the code-mode build workspace could not be prepared: " <> reason,
    )
    BuildUnavailable(reason:) -> #(
      "build_unavailable",
      "the code-mode build could not run: " <> reason,
    )
    ArtifactIncomplete(reason:) -> #(
      "artifact_incomplete",
      "the build produced no usable artifact: " <> reason,
    )
  }

  let details =
    json.Object(list.append(
      [
        #("status", json.String("compile_failed")),
        #("kind", json.String(kind)),
        #("detail", json.String(compile_detail(failure))),
        #("sandbox", enforcement_json(execution.enforcement)),
      ],
      edits_fields(execution),
    ))
  bounded_failure(
    ctx,
    body <> failed_edits_suffix(execution) <> "\n" <> sandbox_text(execution),
    details,
  )
}

// The pointer as a line of its own after the text it belongs to, or nothing.
fn pointer_suffix(modules: List(String)) -> String {
  case codemode_pointer.line(modules) {
    "" -> ""
    line -> "\n" <> line
  }
}

// One line per suggestion, each after the text it belongs to.
fn suggestion_suffix(lines: List(String)) -> String {
  list.map(lines, fn(line) { "\n" <> line }) |> string.concat
}

/// Returns diagnostic details for a compile failure.
fn compile_detail(failure: CompileFailure) -> String {
  case failure {
    BuildRejected(diagnostics:) -> diagnostics
    WorkspaceSetupFailed(reason:) -> reason
    BuildUnavailable(reason:) -> reason
    ArtifactIncomplete(reason:) -> reason
  }
}

/// Formats satellite execution crashes or timeouts into a ToolOutcome.
fn run_failed_outcome(
  execution: Execution,
  failure: RunFailure,
) -> ToolOutcome {
  // Categorize run failure reason into kind and explanatory body.
  let #(kind, body) = case failure {
    DeadlineExceeded -> #(
      "deadline_exceeded",
      "the program ran past its wall budget and the satellite was killed. "
        <> "Nothing it had not already reported survives. Submit a program "
        <> "that does less, or raise `within_ms`.",
    )
    SatelliteGone(reason:) -> #(
      "satellite_gone",
      "the satellite died before the program reported an outcome: " <> reason,
    )
    StartFailed(reason:) -> #(
      "start_failed",
      "the code-mode execution could not start: " <> reason,
    )
    ChannelFaulted(reason:) -> #(
      "channel_faulted",
      "the satellite's capability channel broke protocol: " <> reason,
    )
  }

  tool.failure(
    body
    <> edits_suffix(execution)
    <> failure_line(execution)
    <> "\n"
    <> sandbox_text(execution),
  )
  |> tool.with_details(
    json.Object(list.append(
      [
        #("status", json.String("run_failed")),
        #("kind", json.String(kind)),
        #("detail", json.String(run_failure_detail(failure))),
        #("sandbox", enforcement_json(execution.enforcement)),
        #("calls", call_record.to_json(execution.calls)),
      ],
      list.append(edits_fields(execution), last_failure_fields(execution)),
    )),
  )
}

// The last failed command as a line of its own, or nothing. Callers use it
// only when the program ended in failure: a program that completed handled
// its failed commands itself, so the line would read as a fault it did not
// have.
fn failure_line(execution: Execution) -> String {
  case execution.last_failure {
    Some(failure) -> "\n" <> proc_failure.line(failure)
    None -> ""
  }
}

// The `last_failed_command` detail for clients, present whenever the host
// kept a record, whether or not the model is shown the line.
fn last_failure_fields(execution: Execution) -> List(#(String, JsonValue)) {
  case execution.last_failure {
    Some(failure) -> [#("last_failed_command", proc_failure.to_json(failure))]
    None -> []
  }
}

/// Returns a short string summary of a run failure.
fn run_failure_detail(failure: RunFailure) -> String {
  case failure {
    DeadlineExceeded -> "the wall deadline passed"
    SatelliteGone(reason:) -> reason
    StartFailed(reason:) -> reason
    ChannelFaulted(reason:) -> reason
  }
}

// The program ran. A `Completed` text value is handed over verbatim —
// `report.text` is the common case and quoting it as JSON would only make
// it harder to read — and every other value is rendered as JSON. An
// `Errored` outcome is the program's own controlled failure, so it is an
// `is_error` result: something for the model to react to, not a fault.
/// Formats a completed program outcome into a ToolOutcome response.
fn ran_outcome(
  ctx: Ctx,
  offer: SeamOffer,
  execution: Execution,
  outcome: Outcome,
  manifest_hash: String,
) -> ToolOutcome {
  // Map completed or errored outcome to status and payload.
  let #(status, is_error, body, payload) = case outcome {
    Completed(value:) -> #("completed", False, value_text(value), [
      #("value", value_json(value)),
    ])
    Errored(message:, details:) -> #(
      "program_failed",
      True,
      "the program reported a failure: "
        <> message
        <> case details {
        msgpack.NilValue -> ""
        other -> "\ndetails: " <> value_text(other)
      },
      [
        #("message", json.String(message)),
        #("details", value_json(details)),
      ],
    )
  }

  let details =
    json.Object(
      list.flatten([
        [#("status", json.String(status))],
        payload,
        [
          #("manifest_hash", json.String(manifest_hash)),
          #("sandbox", enforcement_json(execution.enforcement)),
          #("calls", call_record.to_json(execution.calls)),
        ],
        edits_fields(execution),
        last_failure_fields(execution),
      ]),
    )

  // A program that completed handled its failed calls itself, so a hint
  // about them would read as a fault it did not have.
  let pointer = case is_error {
    False -> ""
    True ->
      pointer_suffix(codemode_pointer.failed_call_modules(
        execution.calls,
        offer.allowed_imports,
      ))
  }

  // Format last command failure line if error occurred.
  let last_command = case is_error {
    False -> ""
    True -> failure_line(execution)
  }

  let text =
    body
    <> edits_suffix(execution)
    <> pointer
    <> last_command
    <> "\n"
    <> sandbox_text(execution)

  // Return failure or success outcome bounded by blob limits.
  case is_error {
    True -> bounded_failure(ctx, text, details)
    False -> bounded_success(ctx, text, details)
  }
}

// --- saying what actually ran ---------------------------------------------

/// What the running kernel really enforced, as one line the model can
/// read.
///
/// Both stages are always named, so there is no absence to misread: a
/// stage that reported nothing says why instead of going missing, a
/// skipped layer is listed as skipped rather than folded in with the
/// applied ones, and a degraded stage says so outright. A tool result must
/// never imply a jail that was not applied.
///
/// The line is compact because every result repeats it: layers appear by
/// name only, and two stages that read the same are stated once. The full
/// report, with parameters and skip reasons, is the `sandbox` field of the
/// result details.
///
/// ## Examples
///
/// ```gleam
/// // string.starts_with(codemode.sandbox_text(execution), "sandbox: ")
/// ```
///
pub fn sandbox_text(execution: Execution) -> String {
  let build = execution.enforcement.build
  let node = execution.enforcement.node
  let build_line = enforced_summary(build, "; ")
  let node_line = enforced_summary(node, "; ")

  // Merge identical enforcement lines or report stages separately.
  case build, node {
    // Stages that read the same once reduced to layer names are stated once.
    // Their parameters and skip reasons may differ; the details field keeps
    // both reports in full. A stage with no report is never merged.
    Enforced(..), Enforced(..) if build_line == node_line ->
      "sandbox: build and node " <> build_line <> " (full report in details)."

    _, _ ->
      "sandbox: "
      <> stage_text(build_stage, build)
      <> "; "
      <> stage_text(satellite_stage, node)
      <> " (full report in details)."
  }
}

// `enforced [layers]` plus the degraded and skipped tail, or empty text for a
// stage that made no report. `separator` joins the tail to the layer list.
/// Formats applied and skipped layers of an enforcement report.
fn enforced_summary(report: Report, separator: String) -> String {
  case report {
    Unreported(..) -> ""
    Enforced(applied:, ..) ->
      "enforced ["
      <> layer_names(applied)
      <> "]"
      <> compact_tail(separator, report)
  }
}

/// The stage label for the hermetic build.
pub const build_stage = "the hermetic build"

/// The stage label for the jailed satellite node.
pub const satellite_stage = "the satellite node"

/// Formats the summary text for a single enforcement stage.
fn stage_text(stage: String, report: Report) -> String {
  case report {
    Unreported(reason:) ->
      stage
      <> " made NO enforcement report ("
      <> reason
      <> "), which is not a claim that it was confined"
    Enforced(..) -> stage <> " " <> enforced_summary(report, ", ")
  }
}

// What follows the applied layers: `DEGRADED` whenever the kernel did not
// provide every demanded layer, and the skipped layers by name. A skipped
// layer is never folded into the applied list, so a reader cannot take it for
// one that held. The reasons stay in the details field.
/// Formats the degradation and skipped layer annotations of an enforcement report.
fn compact_tail(separator: String, report: Report) -> String {
  // Describe skipped or degraded layers.
  case report {
    Unreported(..) -> ""
    Enforced(skipped:, degraded:, ..) -> {
      // Format skipped layers list if any were skipped.
      let skipped_text = case skipped {
        [] -> []
        missing -> ["skipped [" <> layer_names(missing) <> "]"]
      }

      // Prepend DEGRADED if enforcement degraded.
      let parts = case degraded {
        True -> ["DEGRADED", ..skipped_text]
        False -> skipped_text
      }

      // Join annotation parts with separator.
      case parts {
        [] -> ""
        _ -> separator <> string.join(parts, ", ")
      }
    }
  }
}

// A layer entry is its name followed by parameters or a reason, such as
// `seatbelt-fs:rw=4,mask=18` or `rlimit-processes: current uid already has
// 1009 processes`. The name is the text before the first `:` or `=`.
/// Normalizes raw layer configuration entries to short layer names.
fn layer_names(entries: List(String)) -> String {
  entries
  |> list.map(fn(entry) {
    // Strip parameters after colon.
    let name = case string.split_once(entry, ":") {
      Ok(#(head, _)) -> head
      Error(Nil) -> entry
    }

    // Strip parameters after equals.
    case string.split_once(name, "=") {
      Ok(#(head, _)) -> string.trim(head)
      Error(Nil) -> string.trim(name)
    }
  })
  |> string.join(", ")
}

fn enforcement_json(reports: Enforcement) -> JsonValue {
  json.Object([
    #("build", stage_json(reports.build)),
    #("node", stage_json(reports.node)),
  ])
}

/// Encodes an enforcement stage Report into structured JSON.
fn stage_json(report: Report) -> JsonValue {
  case report {
    Unreported(reason:) ->
      json.Object([
        #("reported", json.Bool(False)),
        #("reason", json.String(reason)),
      ])
    Enforced(applied:, skipped:, degraded:) ->
      json.Object([
        #("reported", json.Bool(True)),
        #("enforced", json.Array(list.map(applied, json.String))),
        #("skipped", json.Array(list.map(skipped, json.String))),
        #("degraded", json.Bool(degraded)),
      ])
  }
}

// --- values ----------------------------------------------------------------

/// A program's structured value as text: a plain string verbatim,
/// anything else as JSON.
///
/// ## Examples
///
/// ```gleam
/// assert codemode.value_text(msgpack.StringValue("hi")) == "hi"
/// ```
///
pub fn value_text(value: MsgPackValue) -> String {
  case value {
    msgpack.StringValue(value:) -> value
    other -> json.to_string(value_json(other))
  }
}

/// A program's structured value as JSON, so the details field carries it
/// in the vocabulary the rest of a tool result speaks.
///
/// Total over every msgpack shape. Binary becomes a byte-count note
/// because JSON has no bytes and inventing an encoding would let a
/// reader mistake the note for the content; a map with non-string keys
/// renders each key with the same rules, so no entry is silently dropped.
///
/// ## Examples
///
/// ```gleam
/// assert codemode.value_json(msgpack.IntValue(3)) == json.Int(3)
/// ```
///
pub fn value_json(value: MsgPackValue) -> JsonValue {
  case value {
    msgpack.NilValue -> json.Null
    msgpack.BoolValue(value:) -> json.Bool(value)
    msgpack.IntValue(value:) -> json.Int(value)
    msgpack.FloatValue(value:) -> json.Float(value)
    msgpack.StringValue(value:) -> json.String(value)
    msgpack.BinaryValue(bytes:) ->
      json.String(
        "<" <> int.to_string(bit_array.byte_size(bytes)) <> " bytes of binary>",
      )
    msgpack.ArrayValue(items:) -> json.Array(list.map(items, value_json))
    msgpack.MapValue(entries:) ->
      json.Object(
        list.map(entries, fn(entry) {
          #(key_text(entry.0), value_json(entry.1))
        }),
      )
  }
}

fn key_text(key: MsgPackValue) -> String {
  case key {
    msgpack.StringValue(value:) -> value
    other -> json.to_string(value_json(other))
  }
}

// --- bounded results -------------------------------------------------------

// A program's value and a compiler's diagnostics are both unbounded, so
// both go through the blob overflow the other tools use (spec §3.2). A
// blob-store failure falls back to the inline body rather than losing the
// result.
fn bounded_success(ctx: Ctx, text: String, details: JsonValue) -> ToolOutcome {
  bounded(ctx, text, details, False)
}

fn bounded_failure(ctx: Ctx, text: String, details: JsonValue) -> ToolOutcome {
  bounded(ctx, text, details, True)
}

/// Wraps result text in a ToolOutcome, bounding oversized output into blob storage.
fn bounded(
  ctx: Ctx,
  text: String,
  details: JsonValue,
  is_error: Bool,
) -> ToolOutcome {
  case blob.bound(ctx, text) {
    Error(_error) ->
      tool.ToolOutcome(
        content: [tool.text_block(text)],
        details: option.Some(details),
        is_error:,
        terminate: tool.ContinueRun,
      )
    Ok(bounded) ->
      tool.ToolOutcome(
        content: [tool.text_block(blob.bounded_text(ctx.blob_root, bounded))],
        details: option.Some(details),
        is_error:,
        terminate: tool.ContinueRun,
      )
      |> blob.with_blob_details(bounded)
  }
}

// Describe the usable door, not merely a module present in the build seed.
/// Generates description prose describing cap/notes persistence capabilities.
fn notes_guidance(seams: Seams) -> String {
  case
    list.any(offered(seams), fn(offer) {
      list.contains(offer.allowed_imports, "cap/notes")
    })
  {
    False -> ""
    True ->
      "Persist structured analysis with cap/notes.put(key, value), using report.object/list and scalar builders. Later calls read it with notes.get(\"main/analysis\") or notes.list(prefix); keys are relative to agent/, and list returns reusable keys. A put updates your own namespace; reads share this session's blackboard with agent_note/agent_notes. Notes survive execution exit and compaction, are last-write-wins, and notify nobody. Store bulky data in report.emit artifacts or workspace files and keep a small reference note. cap/kv is evictable scratch. In workspace code mode, fs.read(\"note://main/analysis\") returns JSON; note:// is read-only and is not an OS mount. "
  }
}

// Describe the usable door, as for notes. The sentence about ending the turn is
// the one that matters: a program's ask is recorded and returns its id, and
// nothing in the call ends the run, so the model has to.
/// Generates description prose describing cap/attention questions and notes.
fn attention_guidance(seams: Seams) -> String {
  case
    list.any(offered(seams), fn(offer) {
      list.contains(offer.allowed_imports, "cap/attention")
    })
  {
    False -> ""
    True ->
      "Ask the owner with cap/attention.ask(questions, to: None, why: None), building each question with attention.confirm, choose, choose_many, checklist or fill and giving options through attention.alternative. It records the ask and returns its id at once; it does not wait and it does not end your turn, so after the program returns, end your turn yourself and do no more work the answer decides. The answer arrives later as a message from the person that names the ask's id and lists each question, numbered, with the answer under it: Yes or No, the chosen option labels in double quotes, the typed text, or \"Other (not one of the options):\" and the text. An ask must never request a secret: credentials go through grants and approvals. attention.notice(kind, text, path: None, line: None) records a note about something outside your task and never stops anything. "
  }
}

// Say when to use it and what its answer is worth. The signatures say the rest.
/// Generates description prose for cap/infer, when a seam offers it.
fn infer_guidance(seams: Seams) -> String {
  case
    list.any(offered(seams), fn(offer) {
      list.contains(offer.allowed_imports, "cap/infer")
    })
  {
    False -> ""
    True ->
      "For a small judgement on text inside a program, cap/infer.ask(question, about: text, answer: shape) asks a model once, with no tools, and returns a typed value: build the shape with infer.choice, yes_or_no, whole, text, many, both and three. Each call is billed, takes up to a minute and may be refused as bad_answer; run several with cap/task. Put text somebody else wrote in about, never in the question. Decide in code what code can decide, and use strand.spawn for work that needs tools. "
  }
}

// Include only recipes whose entire import surface the host admits. These are
// exact executable programs, not pseudocode that makes the model guess APIs.
/// Generates recipe code examples matching the capabilities of offered seams.
fn recipes_text(seams: Seams) -> String {
  let offers = offered(seams)
  let seam_recipes =
    list.fold(offers, "", fn(text, offer) {
      // Determine required imports for the seam recipe.
      let needed = case offer.seam {
        WorkspaceSeam -> [
          "cap/fs",
          "cap/task",
          "cap/notes",
          "cap/report",
          "gleam/list",
          "gleam/result",
        ]
        OrchestrationSeam -> [
          "cap/strand",
          "cap/notes",
          "cap/report",
          "gleam/list",
          "gleam/result",
        ]
      }

      // Check whether offer admits all required imports for the recipe.
      case
        list.all(needed, fn(name) { list.contains(offer.allowed_imports, name) }),
        offer.seam
      {
        False, _ -> text
        True, WorkspaceSeam ->
          text
          <> "\nWorkspace recipe (seam: workspace): read JSON inputs in parallel, save structured analysis, and export JSON.\n```gleam\n"
          <> codemode_recipes.workspace()
          <> "```\n"
        True, OrchestrationSeam ->
          text
          <> "\nOrchestration recipe (seam: orchestration): bounded child reviews with structured results saved to notes. Results preserve assignment order; keep pending handles and retry only NotStarted work after prior children settle.\n```gleam\n"
          <> codemode_recipes.orchestration()
          <> "```\n"
      }
    })

  // One copy however many seams admit the modules it imports.
  seam_recipes
  <> search_recipe(offers)
  <> shell_probe_recipe(offers)
  <> lsp_edit_recipe(offers)
  <> lsp_sql_recipe(offers)
}

// The search program, when any offer admits every module it imports and
// services the two calls it makes. It is the one recipe a seam that admits
// only `cap/search` can be shown, and it is shown whole for the reason the
// others are: a model with no example writes in the shape of another
// language. It walks a listing and searches each file by name with the
// literal form, which is the sequence models reach for first.
/// Generates the search recipe example if admitted by any offered seam.
fn search_recipe(offers: List(SeamOffer)) -> String {
  let needed = [
    "cap/report", "cap/search", "gleam/int", "gleam/list", "gleam/string",
  ]
  let admits = fn(offer: SeamOffer) {
    list.all(needed, fn(name) { list.contains(offer.allowed_imports, name) })
    && list.contains(offer.serviced_caps, "search.glob")
    && list.contains(offer.serviced_caps, "search.grep")
  }

  // Check whether any seam admits the search recipe's imports and calls.
  case list.any(offers, admits) {
    False -> ""
    True ->
      "\nSearch recipe: list files, then search each one for literal text; `grep_literal_query` needs no escaping and a file path is a valid root.\n```gleam\n"
      <> codemode_recipes.search()
      <> "```\n"
  }
}

// The shell-probe program, when any offer admits every module it imports. It
// is the most common real use of code mode, so it is shown once as a whole
// program that keeps independent probes independent.
/// Generates the shell probe recipe example if admitted by any offered seam.
fn shell_probe_recipe(offers: List(SeamOffer)) -> String {
  let needed = [
    "cap/proc", "cap/report", "gleam/dynamic/decode", "gleam/int", "gleam/json",
    "gleam/list", "gleam/result", "gleam/string",
  ]
  let admits = fn(offer: SeamOffer) {
    list.all(needed, fn(name) { list.contains(offer.allowed_imports, name) })
  }

  // Check whether any seam admits shell probe imports.
  case list.any(offers, admits) {
    False -> ""
    True ->
      "\nShell probe recipe: independent probes keep their own errors; decode `--json` output into typed rows.\n```gleam\n"
      <> codemode_recipes.shell_probes()
      <> "```\n"
  }
}

// The `fs.edit` + `lsp.diagnostics(Some(path))` program, when any offer admits
// its modules and services `lsp.diagnostics`. Pairing a code-mode edit with settled
// diagnostics catches type errors in <1s without spawning a full build.
/// Generates the LSP edit recipe example if admitted by any offered seam.
fn lsp_edit_recipe(offers: List(SeamOffer)) -> String {
  let needed = [
    "cap/fs", "cap/lsp", "cap/report", "gleam/int", "gleam/list", "gleam/option",
    "gleam/string",
  ]
  let admits = fn(offer: SeamOffer) {
    list.all(needed, fn(name) { list.contains(offer.allowed_imports, name) })
    && list.contains(offer.serviced_caps, "lsp.diagnostics")
  }

  // Check whether any seam admits LSP edit capabilities.
  case list.any(offers, admits) {
    False -> ""
    True ->
      "\nLSP edit recipe: apply an exact replacement and check settled diagnostics in one call.\n```gleam\n"
      <> codemode_recipes.lsp_edit()
      <> "```\n"
  }
}

// The `lsp_sql` skeleton, when any offer admits every module it imports.
// It lives here rather than in a module doc because the prelude generator
// keeps only the prose before a doc's first heading, and a recipe is the
// one place the description already carries a whole compiling program.
/// Generates the LSP SQL skeleton recipe if admitted by any offered seam.
fn lsp_sql_recipe(offers: List(SeamOffer)) -> String {
  let needed = [
    "cap/lsp_sql", "cap/report", "gleam/int", "gleam/list", "gleam/string",
  ]
  let admits = fn(offer: SeamOffer) {
    list.all(needed, fn(name) { list.contains(offer.allowed_imports, name) })
  }

  // Check whether any seam admits LSP SQL capabilities.
  case list.any(offers, admits) {
    False -> ""
    True ->
      "\nLSP SQL recipe: capture once, join with SQL, and return every branch as a report.Outcome.\n```gleam\n"
      <> codemode_recipes.lsp_sql_skeleton()
      <> "```\n"
  }
}
