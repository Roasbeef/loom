//// Code mode: `tools/codemode`'s seam, implemented over the real
//// pipeline.
////
//// `tools` cannot see `codemode` — `codemode` already depends on `tools`
//// for the `tool.Collected` its capability router renders — so the two
//// meet here, in the only package that depends on both. `tools/codemode`
//// declares a record of closures in plain data, this module fills it, and
//// the `code_mode` tool stays what a tool is in this codebase: a name, a
//// schema, and a total `run` that turns every failure into a structured
//// result the model can act on.
////
//// ## Flow
////
//// `default_config` → `seam` → `execute` → `execute_after_vetting` → `watching` → `translate`
////
//// 1. `default_config` and the `serving`, `orchestrating` and `over_*`
////    builders fill a `Config`; `discover` finds the toolchain it runs on.
//// 2. `seam` fills the `tools/codemode` record: `offered_seams` and
////    `seam_offer` say which allowlists and capabilities the model may name.
//// 3. `execute` refuses a seam the host does not serve through `unserved`,
////    then vets the source with the seam's own `seam_allowlist`.
//// 4. `execute_after_vetting` prepares this execution's directories, after
////    `check_socket_path` and `prepare_root`, and always removes them again.
//// 5. `exec_config` assembles the pipeline's configuration under the
////    execution's `exec_root`, `pooled_budget` and `build_config`.
//// 6. `watching` wraps the launcher so that a policy refusal at the run
////    stage is reported outward by `reported_refusal`.
//// 7. `translate` and `translate_enforcement` turn the pipeline's outcome
////    and the helper's account into the tool's vocabulary.
//// 8. The routers (`surface_router`, `workspace_router`) service the
////    capability calls the running program makes.
////
//// ## Two seams, one pipeline
////
//// There are two code-mode selections, and `Config.surface` says which
//// this host offers. An Agency-backed host gives both selections the
//// workspace, strand, notes and configured MCP capabilities. The router
//// dispatches each call to the same closure regardless of selection, so
//// an effect and a child operation can share one bounded execution.
//// `default_config` alone has no Agency and offers workspace effects only.
//// The background host adds workflow steps, execution input and granted
//// peer communication. A host may offer either selection alone or both;
//// with both, the tool defaults to workspace.
////
//// Admission and routing both follow the host's configured surface.
//// `execute` refuses a selection the host did not offer before dispatch.
//// The explicit workspace-only posture retains an effect-only allowlist
//// because it has no Agency to answer strand calls. Extension and
//// resident policies remain separate.
////
//// `client/serve` defaults to both selections and takes the choice as
//// a setting; a host assembling its own registry passes
//// `codemode.seam(codemode.orchestrating(config, over: agency))`, or
//// `codemode.serving(config, codemode.BothSeams, over: agency)` to leave
//// the choice to the model.
////
//// `serving` also installs a narrow notes door on either seam. Its two
//// callbacks cannot spawn or message agents. The same optional door gates
//// cap/notes imports, prompt guidance, routing, and lifetime quotas, and
//// extension and resident surfaces never inherit it.
////
//// `over_evolution` is the same arrangement for the session's governed
//// evolution plane, and the only route evolution has: there are no direct
//// evolution tools. `cap/evolution` is on no static allowlist, so the import,
//// the rendered surface, the six `evolution.*` names and their router arm
//// appear together on a session that owns the plane and nowhere else.
//// Candidates are vetted under `without_evolution`, so a selected program can
//// never import the module and call back into the plane that is running it.
////
//// `over_lsp` is the same arrangement for the session's language-server
//// door (ADR-015 §6), and for a reason with a price on it. `cap/lsp` is
//// on no static allowlist (`codemode/vet/policy.default_cap_modules`), so
//// its type surface enters the `code_mode` description, the `lsp.*` names
//// enter the serviced list, the import is admitted and the router arm is
//// installed only on a host whose door is present. A host with no
//// `[lsp.<name>]` server pays no cached bytes for a module that could only
//// refuse, and a program there that imports it is refused at vetting with
//// the reason rather than at its first call.
////
//// ## One execution, one identity, one budget
////
//// Everything a code-mode call does — the hermetic `gleam build`, the
//// jailed `erl`, and every capability call the running program makes —
//// is dispatched under the calling strand's own `{op_id, step_id}`. That
//// pair is the *batch* identity the broker pools budget on
//// (`packages/broker/CLAUDE.md`, "Budget is pooled per execution"), so
//// using it rather than a minted one has three consequences worth stating
//// plainly: the compile and the run draw on one ledger and one wall
//// deadline instead of two, `broker.abort` on the operation reaches the
//// build and the node alike, and a program that fans out buys parallelism
//// rather than extra resources.
////
//// The pair is not unique per execution and nothing here should assume it
//// is: `code_mode` is `tool.Exclusive`, which forbids a concurrent start
//// and nothing more, so one batch may hold two `code_mode` calls at
//// different source indices. `{op_id, step_id, source_index}` is the
//// execution identity; `exec_root` digests that triple, and the ledger
//// keys on the pair deliberately (`docs/adr/005-budget-pooling-
//// granularity.md`, "Two programs in one batch").
////
//// The pooled cap must be at least two — the satellite node itself holds
//// one outstanding effect for its whole life, so a cap of one would starve
//// every `cap_call` the program makes; `launch` refuses such a budget in
//// band rather than hanging.
////
//// ## What an approved escalation widens
////
//// The same threaded identity carries the grants an approval attributed
//// to this execution (`identity.widened_by`), and the pipeline composes
//// them at the *run* phase alone: the satellite node's clearance and
//// every capability call the program makes. The hermetic build is never
//// widened — see `codemode/identity`, "The widening, and why it lives
//// here" — and there is no session-wide grant list anywhere below, so an
//// approval that cannot be attributed to one execution widens nothing.
////
//// `approved_grants` reads `Request.grants`, which `tools/codemode.request`
//// fills from `tool.Ctx.grants` — so an approval consumed for this call
//// reaches the run phase, and only the run phase.
////
//// ## Reporting a refusal outward, so that something can mint one
////
//// The paragraph above is the half of the loop that *spends* an approval.
//// The other half is where one comes from, and for a long time there was
//// nowhere: this module clears through the broker it holds rather than
//// through `tool.Ctx.clear_call`, so a policy refusal inside a code-mode
//// execution reached no escalation plane and no durable record, and there
//// was nothing for a human to approve (#97).
////
//// So `execute` **watches** the one stage an approval could widen and
//// reports what composition refused, as a `codemode_tool.PolicyRefusal`
//// beside the outcome. It is a peer of the enforcement report and not a
//// field inside it, for the reason `codemode`'s own `widening` is one: an
//// enforcement report is the helper's verbatim account of a stage that
//// *ran*, and a refusal is the harness deciding a stage may not.
////
//// That stage is the satellite **launch**, and it is the only one, which
//// is a decision about what "a policy refusal for a whole execution"
//// means rather than an omission. The pipeline clears on policy in three
//// places and the other two are unraisable, each for its own reason.
////
//// The **hermetic build** clears with no grants at all:
//// `identity.build_phase` drops this execution's approval before the
//// build composes anything, because grants apply *after* the meet and one
//// reaching the build would undo the offline, pinned property the build
//// exists to have. A build refused on policy is therefore an operator's
//// misconfiguration and no answer a human could give would change it —
//// asking would be filing a decision nobody can act on. The model reads
//// the build's own verbatim reason in `CompileFailed` regardless.
////
//// A **capability call** refused inside a running program is refused
//// after the program has already performed effects. The one thing an
//// approval buys is a re-execution (design §5.3), `code_mode` is
//// `replay: tool.Never` precisely because a program's capability calls
//// have nothing to reconcile onto, and re-running a submission to widen
//// its seventh call would replay the first six. The consent unit would be
//// wrong too: a human is asked about the *program*, and by then the
//// program is half-spent. So that refusal is handed to the program, which
//// is the party that can still route around it, and to the model in the
//// outcome the program returns.
////
//// The launch is the one refusal with none of those problems: the node
//// has not started, so no capability call has been serviced and nothing
//// of the program has run. A re-execution under the widened policy
//// repeats no effect, and the action a human consents to is still the
//// whole submitted program.
////
//// The watching is done by wrapping the `satellite.Launcher` the pipeline
//// already takes as an injected value, and asking — only once the launch
//// has already refused — the same policy question the launch asked:
//// `policy.compose` over the same base, the same requirements (through
//// `launch.node_requirements`, the launch's own function, so there is
//// nothing here to drift), and the same grants. Nothing is
//// re-implemented and no reason text is parsed.
////
//// ## The two env names, and why they are added here
////
//// The boot runtime inside the satellite finds its socket and its token
//// through `LOOM_CAP_SOCK` and `LOOM_CAP_TOKEN_FILE`, which the launcher
//// sets itself and a caller's `env` cannot shadow. Policy composition
//// takes the meet, so an execution whose base policy does not *name* those
//// two variables composes them away and the node comes up unable to find
//// the channel it exists to speak on — reported honestly as a launch
//// refusal, but a dead feature all the same.
////
//// `execution_policy` therefore derives the base a code-mode execution
//// runs under from the session base by adding exactly those two names and
//// nothing else. Their values are the harness's own paths, minted per
//// execution and never model-supplied, so this widens what the launcher
//// may *state* rather than what a program may reach: the jail, the token
//// binding, and the broker's per-call policy check are all untouched. It
//// is written as one small named function precisely so it stays auditable
//// rather than diffusing into the wiring.
////
//// ## Where an execution's files live
////
//// Under `work_root`, one directory per `{op_id, step_id, source_index}`
//// — named by a short digest of that triple, for reasons `exec_root`
//// explains — holding
//// the cloned build seed, the compiled `.beam` set, and the private token
//// file. Two properties fall out of the placement. It is inside the
//// workspace, so the session base already makes it writable and no
//// policy has to be widened to build there; and it is unique per
//// execution, so neither two strands running code mode at the same time
//// nor two `code_mode` calls in one batch can share a build root. The
//// directory is removed once the execution settles — the seed clone is
//// large and every build clones it fresh anyway.
////
//// The cap socket is the one file that does not live there. An AF_UNIX
//// path is limited to about 100 bytes, so it is bound in a directory of
//// its own under the socket root (`socket_directory`): `<state root>/run`
//// under the daemon, masked from every jail, and granted to the one
//// satellite that connects to it (`reaching_socket`). That directory is
//// keyed on the same triple and removed before the build directory retires.
//// Derives the capability surface from seams setting and Agency.
////
//// Verifies that the derived prefix contains a valid ERTS installation tree.
////
//// Formats refusal message when a toolchain mount shadows a protected host region.
////
//// Determines the source of a toolchain mount region for error reporting.
////
//// Assembles available seam offers based on configured surface.
////
//// Constructs a SeamOffer record for a specific seam.
////
//// Performs execution setup, watches execution, and collects results.
////
//// Constructs an execution report for code that failed source vetting.
////
//// Wraps satellite launcher to intercept and report launch refusals.
////
//// Formats refusal execution result when requested seam is unserved.
////
//// Computes hashed socket directory path under state root.
////
//// Constructs tool context for evolution operations in code mode.
////
//// Refusal handler when artifact emission is unconfigured on owner.
////

import broker/broker.{type Broker}
import broker/budget.{type Budget}
import broker/escalation
import broker/exec
import broker/framing.{type CapOutcome}
import broker/policy.{type Grant, type SandboxPolicy}
import broker/token
import client/host_seam
import client/install
import client/internal/build_cleanup
import client/internal/ffi_os
import client/jobseam
import client/jobtools
import client/lsp/codemode_rename
import client/mcp as mcp_wiring
import client/owner_services
import client/scheduleseam
import client/scratch
import codemode/artifact
import codemode/attention as codemode_attention
import codemode/build
import codemode/codemode as pipeline
import codemode/compile
import codemode/enforcement
import codemode/evolution as codemode_evolution
import codemode/identity
import codemode/infer
import codemode/launch
import codemode/lsp as codemode_lsp
import codemode/notes
import codemode/observation as codemode_observation
import codemode/orchestration
import codemode/satellite
import codemode/search as search_router
import codemode/seed
import codemode/tool_gate
import codemode/vet
import codemode/vet/policy as vet_policy
import codemode/workspace
import core/clock.{type Clock}
import core/ids.{type OpId}
import filepath
import gleam/bit_array
import gleam/bool
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import lsp/observation
import lsp/query
import simplifile
import tools/agent.{type Agency, type Caller, type Refusal}
import tools/attention as tool_attention
import tools/blob
import tools/call_record
import tools/codemode as codemode_tool
import tools/directory_access
import tools/fs
import tools/schedule as schedule_tool
import tools/search
import tools/tool

/// The smallest pooled outstanding-effect cap a satellite can live under:
/// the node holds one for its whole life, so anything less starves the
/// program's first capability call. `launch` enforces the same floor.
pub const minimum_outstanding = 2

/// Who is told of the calls a program makes.
pub type Watch {
  Watch(
    /// Wraps the check of one execution's calls. It runs in the call's own worker
    /// and may refuse a call the check let through.
    admit: fn(codemode_tool.Request, satellite.Precheck) -> satellite.Precheck,
    /// Told how each call of one execution ended, before the program is.
    settled: fn(codemode_tool.Request) ->
      fn(satellite.CapRequest, framing.CapOutcome) -> Nil,
  )
}

/// Everything the production seam needs beyond one request.
///
/// Constructor invariants: `work_root` is an absolute directory inside the
/// workspace the sessions' base policy makes writable; `gleam_path`,
/// `erl_path` and `seed_root` are the located toolchain
/// (`discover`); `toolchain_path` is a `PATH` covering both executables,
/// because `gleam build` shells out to `erl`; `max_outstanding` is at
/// least `minimum_outstanding`; and `default_within_ms` is at most
/// `max_within_ms`.
pub type Config {
  Config(
    /// The running broker every jailed stage is dispatched through.
    broker: Broker,
    /// The session's one clock; deadlines here are absolute Unix ms.
    clock: Clock,
    /// Token entropy for the cap channel.
    entropy: fn(Int) -> BitArray,
    /// Where per-execution directories are created.
    work_root: String,
    /// Where each execution's cap-socket directory is created, or `None`
    /// to create it under `work_root` beside the execution directory.
    ///
    /// A separate root because an AF_UNIX path is limited to about 100
    /// bytes and `work_root` is inside the workspace, whose depth the
    /// operator chooses (issue #611). The daemon sets it to
    /// `<state root>/run`, whose length does not depend on any
    /// workspace; `socket_directory` says what lives under it and
    /// `reaching_socket` says how one satellite's jail is given its own
    /// directory there and no other.
    socket_root: Option(String),
    /// The prepared build seed (`make codemode-seed`).
    seed_root: String,
    /// Absolute path to `gleam`.
    gleam_path: String,
    /// Absolute path to `erl`.
    erl_path: String,
    /// A `PATH` for the hermetic build, covering both executables.
    toolchain_path: String,
    /// The filesystem regions a jailed satellite must have inside its
    /// jail, stated as explicit mounts: the two toolchain prefixes and
    /// the build seed (`toolchain_mounts`).
    ///
    /// Held here rather than re-derived at each launch because two
    /// readers need the same value — the launcher, which puts it in the
    /// node's requirements, and `client/serve`, which puts it in the
    /// session base. Composition takes the meet by path, so the two
    /// lists agreeing is what keeps a launch from narrowing.
    host_mounts: List(policy.Mount),
    /// Which of the two seams this host's `code_mode` serves. It decides
    /// the vetting allowlist *and* the capability router together; see
    /// the module doc for why that is one field.
    surface: Surface,
    /// Whether a strand holds a tool in its active list, which the host
    /// asks per call so a program is held to the tool list its strand is
    /// (`codemode/tool_gate`). `serving` fills it from the Agency, for
    /// every seam selection. `None` is a host with no messaging plane, and
    /// it means no strand tool list is consulted, as there is no durable
    /// configuration to consult.
    strand_tools: Option(fn(Caller, String) -> Result(Nil, Refusal)),
    /// An optional fixed execution deadline captured at async admission.
    fixed_deadline: Option(Int),
    /// Adds a harness-bound capability router for this execution only.
    wrap_router: fn(codemode_tool.Request, satellite.CapRouter) ->
      satellite.CapRouter,
    /// Who is told of every call a program makes, before it is served and after
    /// it (protocol-change/164). `None` on a daemon that records no calls.
    watch: Option(Watch),
    /// The shared blackboard data door, installed independently of agent
    /// orchestration. None removes its imports, signatures, and routing.
    notes: Option(notes.Door),
    /// The attention door behind `attention.*`, answered by the same closures
    /// the `ask` and `notice` tools hold. None removes its imports,
    /// signatures, routing and quotas.
    attention: Option(codemode_attention.Door),
    /// The model behind `infer.ask`. None removes its import, its signatures,
    /// its routing and its quota.
    infer: Option(infer.Door),
    /// Where the session keeps its content-addressed blobs, and
    /// therefore where a `report.emit` artifact lands.
    ///
    /// The *same* directory `tool.Ctx.blob_root` names, deliberately: an
    /// artifact a program emitted and an oversized `bash` output that
    /// overflowed are the same kind of thing under the same addressing
    /// scheme, and two stores would mean an id that means one thing here
    /// and another there. `client/serve` computes the root once and hands
    /// the same string to this field (`into_blobs`) and to the tool
    /// context, so the two cannot drift. `default_config` fills
    /// `default_blob_root` for a host that has no state directory.
    blob_root: String,
    /// The ephemeral scratch store `kv.*` reads and writes.
    ///
    /// A seam over a process name rather than a store of its own: the
    /// store is session-scoped and supervised, and this configuration is
    /// assembled before it is started (`client/scratch`). A host that
    /// wired none hands out `scratch.none()`, whose calls refuse in band
    /// naming the reason — never a silent success, which a program would
    /// read as an eviction and loop on.
    scratch: Scratch,
    /// The scheduling door `schedule.*` reaches, or `None` when the
    /// operator shut it.
    ///
    /// A door rather than a runtime, for the same reason `scratch` is a
    /// seam over a name: this configuration is assembled before
    /// `api.open` has returned a runtime, and the door closes over the
    /// borrow instead (`client/scheduleseam.door`). `None` leaves the
    /// three capabilities unrouted, so a program calling one meets the
    /// ordinary unknown-capability denial rather than a door that always
    /// refuses — the same posture the tool registry takes, one layer
    /// down.
    schedules: Option(scheduleseam.Door),
    /// The background-jobs door `job.*` reaches, or `None` when this
    /// host stood no jobs actor up.
    ///
    /// A door for the reason `schedules` is one, and gated differently:
    /// the five capabilities are routed either way, and a `None` here
    /// becomes `workspace.no_jobs()` — every call refusing in band. That
    /// is the opposite of the scheduling posture and it is deliberate. A
    /// schedule is a plane an operator can shut, so an unrouted
    /// capability is the honest answer; a job is offered to the model
    /// unconditionally through `bash`'s `mode` argument, so a program
    /// that could not even ask would be the surprising half of the pair.
    jobs: Option(jobseam.Door),
    /// The MCP servers this host reached at boot, if any.
    ///
    /// One field for the same reason `surface` is one: a configured
    /// server widens the workspace seam's allowlist, adds its rendered
    /// module surface to the description, puts its generated source in
    /// the hermetic build, and adds a router arm — four halves of one
    /// decision, and a host that could set them apart would eventually
    /// set them apart. `mcp.none()` is the empty layer every host has
    /// until an operator configures a server.
    mcp: McpLayer,
    /// The session's language-server door, or `None` when no
    /// `[lsp.<name>]` server is configured.
    ///
    /// One field for the reason `mcp` is one: the door admits `cap/lsp`,
    /// renders its surface into the description, advertises the seven
    /// `lsp.*` capabilities and installs their router arm, and a host that
    /// could set those apart would eventually advertise a module it cannot
    /// serve. The field holds the door and not a `codemode/lsp.Seam`
    /// because the seam's applied rename is bound to one execution's
    /// workspace, grants and protected list, so it is built per request
    /// (`client/lsp/codemode_rename`).
    lsp: Option(query.Door),
    /// The finite observation door, admitted only beside the native LSP door.
    observation: Option(observation.Door),
    /// Builds the six governed-evolution operations for one execution, or
    /// `None` on a session that owns no evolution plane.
    ///
    /// One field for the reason `lsp` is one: it admits `cap/evolution`,
    /// advertises the six `evolution.*` names and installs their router arm,
    /// and a host that could set those apart would eventually advertise a
    /// module it cannot serve. The field holds a builder over the dispatching
    /// `tool.Ctx` and not a door, because the plane is opened after this
    /// configuration is assembled (it needs the finished configuration as its
    /// own host) and every operation must be bound to one execution's
    /// coordinates. The workspace seam alone sees it.
    evolution: Option(fn(tool.Ctx) -> codemode_evolution.Door),
    /// The seam the host that embeds this session defined for it, or `None`
    /// for Loom's own seams unchanged (protocol-change/111).
    ///
    /// One field for the reason `mcp` is one: it narrows the allowlist,
    /// withdraws withheld names from what the description advertises, adds
    /// the host module's surface and generated source, and installs the arm
    /// that refuses withheld names and answers the host module. Set it with
    /// `over_host`.
    host: Option(host_seam.Layer),
    /// The pooled outstanding-effect cap for a whole execution.
    max_outstanding: Int,
    /// How long the hermetic build itself may take.
    build_timeout_ms: Int,
    /// How long to wait for the satellite to connect back.
    accept_timeout_ms: Int,
    /// How long to wait for one capability call's settlement.
    call_timeout_ms: Int,
    /// The wall budget used when a call names none.
    default_within_ms: Int,
    /// The ceiling a call's `within_ms` is clamped to.
    max_within_ms: Int,
  )
}

/// The MCP layer a host serves code mode over: `client/mcp`'s own type,
/// aliased so a `Config` reads without a second import at every call
/// site.
pub type McpLayer =
  mcp_wiring.Layer

/// The scratch-store seam a host serves `kv.*` over: `client/scratch`'s
/// own type, aliased for the reason `McpLayer` is.
pub type Scratch =
  scratch.Scratch

/// The same host configuration, serving `kv.*` over a running scratch
/// store.
///
/// A host that never calls this serves `scratch.none()`, and every
/// `kv.*` call refuses in band saying so. That is the honest default: a
/// store nobody started cannot hold anything, and answering `Ok` to a
/// `set` that vanished is worse than refusing it.
///
/// ## Examples
///
/// ```gleam
/// // codemode.default_config(broker, clock, workspace, toolchain)
/// // |> codemode.over_scratch(scratch.seam(name, timeout_ms: 1000))
/// ```
///
pub fn over_scratch(config: Config, store: Scratch) -> Config {
  Config(..config, scratch: store)
}

/// The same host configuration, binding every cap socket under `root`
/// rather than under the workspace. `None` keeps the socket directories
/// under `work_root`.
///
/// `client/serve` passes `<state root>/run` for a daemon-managed session,
/// which is how a workspace of any depth gets a socket path under the
/// kernel's limit (issue #611).
///
/// ## Examples
///
/// ```gleam
/// // codemode.default_config(broker, clock, workspace, toolchain)
/// // |> codemode.sockets_under(Some("/home/o/.loom/run"))
/// ```
///
pub fn sockets_under(config: Config, root: Option(String)) -> Config {
  Config(..config, socket_root: root)
}

/// The same host configuration, serving `schedule.*` over one scheduling
/// door.
///
/// A host that never calls this leaves the three capabilities unrouted,
/// so a program calling one meets the ordinary unknown-capability denial
/// — which is what an operator who shut the door should get, and is a
/// clearer answer than a door that exists and always refuses.
///
/// ## Examples
///
/// ```gleam
/// // codemode.over_schedules(config, scheduleseam.door(wiring))
/// ```
///
pub fn over_schedules(
  config: Config,
  door: Option(scheduleseam.Door),
) -> Config {
  Config(..config, schedules: door)
}

/// The same host configuration, serving `evolution.*` over a builder of the
/// six operations for one execution.
///
/// A host that never calls this leaves `cap/evolution` unimportable and its
/// names unrouted, so a trial session, an executor-placed workspace and an
/// embedder with no catalogue pay no cached bytes for it.
///
/// ## Examples
///
/// ```gleam
/// // codemode.over_evolution(config, Some(fn(ctx) { door_for(ctx) }))
/// ```
///
pub fn over_evolution(
  config: Config,
  builder: Option(fn(tool.Ctx) -> codemode_evolution.Door),
) -> Config {
  Config(..config, evolution: builder)
}

/// The configuration evolution itself vets and runs candidates under: this
/// one, with the evolution door withdrawn.
///
/// A candidate program is selected by an operator and then runs inside a
/// session that owns the plane. If it could import `cap/evolution` it could
/// propose, test or invoke another candidate from inside its own run, which
/// today is stopped only by the owner being busy. Withdrawing the door here
/// makes the allowlist, and therefore the identity hash that covers it, say
/// so (`evolution/identity`).
///
/// ## Examples
///
/// ```gleam
/// // codemode.seam_allowlist(codemode.without_evolution(config), seam)
/// //   does not admit `cap/evolution`
/// ```
///
pub fn without_evolution(config: Config) -> Config {
  Config(..config, evolution: None)
}

/// The same host configuration, serving `job.*` over one background-jobs
/// door.
///
/// The same door the `job_*` tools and `bash`'s `mode` argument call, so
/// a job started from a program and one started from a tool call are the
/// same record with the same owner and either surface can read or stop
/// what the other started. A host that never calls this routes the five
/// capabilities to closures that refuse in band — see `Config.jobs`.
///
/// ## Examples
///
/// ```gleam
/// // codemode.over_jobs(config, option.Some(jobseam.door(wiring)))
/// ```
///
pub fn over_jobs(config: Config, door: Option(jobseam.Door)) -> Config {
  Config(..config, jobs: door)
}

/// The same host configuration, writing `report.emit` artifacts into a
/// blob root other than `default_blob_root`. The daemon always does this,
/// with the root `client/serve` computes from the session's state.
///
/// ## Examples
///
/// ```gleam
/// // codemode.into_blobs(config, "/var/lib/loom/blobs")
/// ```
///
pub fn into_blobs(config: Config, blob_root: String) -> Config {
  Config(..config, blob_root:)
}

/// Which of the two code-mode seams a host serves, and what the
/// orchestration one needs to be served with.
///
/// The variants carry different things because they *are* different
/// things: a workspace program needs nothing beyond the pipeline, and an
/// orchestration program needs the messaging plane it orchestrates
/// through and the ceiling on how much of it one execution may spend.
///
/// A host with no messaging plane offers the effect-only workspace
/// posture. There is deliberately no `Orchestration` without an `Agency`:
/// a host that offered `cap/strand` and answered every call
/// `strands_unavailable` would advertise an unusable tool surface.
///
/// `Both` lets the model name either selection. Both route the same
/// capabilities when the host has an Agency, with workspace as the default.
pub type Surface {
  /// Workspace effects on a host with no Agency.
  Workspace

  /// The full code-mode surface under the orchestration selection.
  Orchestration(agency: Agency, spawn_ceiling: Int)

  /// Both full-surface selections, defaulting to workspace.
  Both(agency: Agency, spawn_ceiling: Int)
}

/// Which seams a host means to serve, as a *setting*: the choice a flag
/// or a config file can carry, before there is an `Agency` to serve the
/// orchestration seam with. `serving` turns one of these plus an Agency
/// into the `Surface` a `Config` holds.
pub type Seams {
  /// The workspace seam alone.
  WorkspaceOnly

  /// The orchestration seam alone.
  OrchestrationOnly

  /// Both, with the submission choosing. This is the shipped server default.
  BothSeams
}

/// The same host configuration, serving the seams a setting names over a
/// messaging plane.
///
/// The offered selections, router, and spawn ceiling share one host
/// configuration so the model-visible surface matches the calls served.
///
/// ## Examples
///
/// ```gleam
/// // codemode.default_config(broker, clock, workspace, toolchain)
/// // |> codemode.serving(codemode.BothSeams, over: agency_seam)
/// ```
///
pub fn serving(config: Config, seams: Seams, over agency: Agency) -> Config {
  Config(
    ..config,
    strand_tools: Some(agency.holds),
    notes: Some(notes.Door(put: agency.note, scan: agency.notes)),
    surface: surface_of(seams, agency),
  )
}

/// The same host configuration, answering `infer.ask` with a model, or with
/// nothing for a session that makes no requests beside its own turns.
///
/// ## Examples
///
/// ```gleam
/// // codemode.inferring(config, over: Some(infer.door(gateway, opened)))
/// ```
///
pub fn inferring(config: Config, over door: Option(infer.Door)) -> Config {
  Config(..config, infer: door)
}

/// The same host configuration, answering `attention.ask` and
/// `attention.notice` with the closures the `ask` and `notice` tools hold.
///
/// The door is built from the tools' own seam so the bound checks, the strand
/// check and the record writes have one implementation, as `serving` builds
/// the notes door from the Agency that registers `agent_note`.
///
/// ## Examples
///
/// ```gleam
/// // codemode.default_config(broker, clock, workspace, toolchain)
/// // |> codemode.attending(over: attention.seam(wiring))
/// ```
///
pub fn attending(
  config: Config,
  over seam: tool_attention.Attention,
) -> Config {
  Config(..config, attention: Some(door_of(seam)))
}

/// The door over the tools' closures.
fn door_of(seam: tool_attention.Attention) -> codemode_attention.Door {
  codemode_attention.Door(ask: seam.ask, notice: seam.notice)
}

/// The surface a setting and an Agency make, shared by a host that serves code
/// mode and by an owner that only answers for one.
fn surface_of(seams: Seams, agency: Agency) -> Surface {
  let spawn_ceiling = orchestration.default_spawn_ceiling

  // Select surface variant based on seams mode.
  case seams {
    WorkspaceOnly -> Workspace
    OrchestrationOnly -> Orchestration(agency:, spawn_ceiling:)
    BothSeams -> Both(agency:, spawn_ceiling:)
  }
}

/// The same host configuration, serving the orchestration seam over a
/// messaging plane instead of the workspace seam.
///
/// ## Examples
///
/// ```gleam
/// // codemode.default_config(broker, clock, workspace, toolchain)
/// // |> codemode.orchestrating(over: agency.seam(agency_config))
/// ```
///
pub fn orchestrating(config: Config, over agency: Agency) -> Config {
  serving(config, OrchestrationOnly, over: agency)
}

/// The same host configuration, serving the workspace seam over the MCP
/// servers this host reached at boot.
///
/// A layer with no servers changes nothing — no module is allowed, no
/// surface rendered, no arm routed — so a host may call this
/// unconditionally with whatever `client/mcp.start` returned.
///
/// ## Examples
///
/// ```gleam
/// // codemode.default_config(broker, clock, workspace, toolchain)
/// // |> codemode.over_mcp(layer)
/// ```
///
pub fn over_mcp(config: Config, layer: McpLayer) -> Config {
  Config(..config, mcp: layer)
}

/// The same host configuration, serving `lsp.*` over the session's
/// language-server door, or withdrawing it with `None`.
///
/// `None` is what every host has until an operator configures an
/// `[lsp.<name>]` server, and it changes nothing a program can see beyond
/// `cap/lsp` being absent: no import admitted, no surface rendered, no
/// capability advertised, no arm routed. So a host may call this
/// unconditionally with whatever its manager returned.
///
/// ## Examples
///
/// ```gleam
/// // codemode.default_config(broker, clock, workspace, toolchain)
/// // |> codemode.over_lsp(option.Some(door))
/// ```
///
pub fn over_lsp(config: Config, door: Option(query.Door)) -> Config {
  Config(..config, lsp: door)
}

/// Adds finite capture beside an installed native LSP door.
///
/// ## Examples
///
/// ```gleam
/// // config |> codemode.over_lsp_observation(Some(observation_door))
/// ```
pub fn over_lsp_observation(
  config: Config,
  door: Option(observation.Door),
) -> Config {
  Config(..config, observation: door)
}

/// The same host configuration, under a seam the embedding host defined
/// (`client/host_seam`, protocol-change/111).
///
/// The layer narrows the workspace and orchestration seams alike, and only
/// those: an installed extension and a resident hook keep the allowlists
/// they were installed and frozen under. `None` restores Loom's own seams.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(layer) = host_seam.build(seam)
/// // config |> codemode.over_host(option.Some(layer))
/// ```
pub fn over_host(config: Config, layer: Option(host_seam.Layer)) -> Config {
  Config(..config, host: layer)
}

/// The vetting allowlist one seam judges a submission against.
///
/// Indexed by the seam and not by the surface: a program is vetted
/// against exactly the seam it named, so the refusal it reads is about
/// the surface it asked for rather than about the host's default.
///
/// ## Examples
///
/// ```gleam
/// // codemode.seam_policy(vet_policy.WorkspaceSeam) == vet_policy.default()
/// ```
///
pub fn seam_policy(seam: vet_policy.Seam) -> vet_policy.VetPolicy {
  vet_policy.for_seam(seam)
}

/// The vetting allowlist *this host* judges a submission against: the
/// seam's own, widened by the capability modules the MCP layer
/// generated at boot, by `cap/notes` where a blackboard door is wired,
/// and by `cap/lsp` where a language-server door is.
///
/// The widening is per host and cannot be otherwise. A generated
/// `cap/mcp/<server>` façade exists only where that server is
/// configured, so no static list in `codemode/vet/policy` could name
/// one; `cap/mcp` — the types-only vocabulary the façades import — stays
/// off every static seam for the same reason, and is allowed here
/// beside them (`vet_policy.harness_only_cap_modules`).
///
/// It widens nothing on a host with no servers, which is every host
/// until an operator configures one.
///
/// ## Examples
///
/// ```gleam
/// // vet_policy.allowed_imports(codemode.seam_allowlist(config, seam))
/// ```
///
pub fn seam_allowlist(
  config: Config,
  seam: vet_policy.Seam,
) -> vet_policy.VetPolicy {
  // The selected surface and seam determine which imports may be exposed.
  let base = case config.surface, seam {
    Workspace, vet_policy.WorkspaceSeam -> vet_policy.workspace_effects()
    _, _ -> seam_policy(seam)
  }

  let allowed =
    mcp_wiring.allowed_imports(seam_mcp(config, seam))
    |> list.fold(base, vet_policy.allow)

  // The notes door is admitted only when notes are configured for this seam.
  let noted = case notes_on(config, seam) {
    None -> allowed
    Some(_) -> vet_policy.allow(allowed, "cap/notes")
  }

  // The attention door is admitted only when the host wired its closures.
  let noted = case attention_on(config, seam) {
    None -> noted
    Some(_) -> vet_policy.allow(noted, "cap/attention")
  }

  // The inference door is admitted only when the host has a model behind it.
  let noted = case infer_for(config.infer, seam) {
    None -> noted
    Some(_) -> vet_policy.allow(noted, "cap/infer")
  }

  // Include evolution module when configured.
  let noted = case evolution_on(config, seam) {
    None -> noted
    Some(_) -> vet_policy.allow(noted, "cap/evolution")
  }

  // Include language server modules when configured.
  let widened = case lsp_on(config, seam) {
    None -> noted
    Some(_) -> {
      let native = vet_policy.allow(noted, "cap/lsp")

      // Include LSP SQL module when observation is configured.
      case observation_on(config, seam) {
        None -> native
        Some(_) -> vet_policy.allow(native, "cap/lsp_sql")
      }
    }
  }

  // A host's own seam is applied last, so it narrows everything the doors
  // above widened and adds its module after the narrowing.
  case host_on(config, seam) {
    None -> widened
    Some(layer) -> host_seam.narrow(layer, widened)
  }
}

// Both code-mode selections see the host's configured MCP layer. Every
// derived contribution reads through here, keeping imports, generated
// source, advertised surfaces and serviced calls aligned. Installed
// extensions retain their separate authority; resident hooks have no
// capability loader.
fn seam_mcp(config: Config, seam: vet_policy.Seam) -> McpLayer {
  mcp_for(config.mcp, seam)
}

/// Selects appropriate MCP layer for the given seam.
fn mcp_for(layer: McpLayer, seam: vet_policy.Seam) -> McpLayer {
  case seam {
    vet_policy.WorkspaceSeam | vet_policy.OrchestrationSeam -> layer

    // The extension seam sees none of it either, and for a different
    // reason than the orchestration seam's: an extension's allowlist is
    // fixed at install and recorded, and a per-host widening applied
    // afterwards would make an installed extension's reach depend on
    // configuration the record never saw.
    // The resident seam has no loader and therefore no host to widen
    // from; it reaches nothing at all, MCP included.
    vet_policy.ExtensionSeam | vet_policy.ResidentSeam -> mcp_wiring.none()
  }
}

/// Every seam a surface serves, the default first.
///
/// ## Examples
///
/// ```gleam
/// assert codemode.surface_seams(codemode.Workspace)
///   == [vet_policy.WorkspaceSeam]
/// ```
///
pub fn surface_seams(surface: Surface) -> List(vet_policy.Seam) {
  case surface {
    Workspace -> [vet_policy.WorkspaceSeam]
    Orchestration(..) -> [vet_policy.OrchestrationSeam]
    Both(..) -> [vet_policy.WorkspaceSeam, vet_policy.OrchestrationSeam]
  }
}

/// The seam a submission that names none is judged against: the first one
/// this surface serves.
///
/// ## Examples
///
/// ```gleam
/// assert codemode.surface_seam(codemode.Workspace)
///   == vet_policy.WorkspaceSeam
/// ```
///
pub fn surface_seam(surface: Surface) -> vet_policy.Seam {
  case surface {
    Workspace | Both(..) -> vet_policy.WorkspaceSeam
    Orchestration(..) -> vet_policy.OrchestrationSeam
  }
}

/// The capability names one seam's router actually services. Published
/// through the seam so the tool's description tells the model the truth
/// rather than a copy that can drift from the router.
///
/// ## Examples
///
/// Each full-surface selection includes the jailed process router, the
/// workspace bridge, read-only search, and the Agency's strand calls.
/// The modules that answer them own these lists. `report.emit` appears in
/// both underlying routers and is advertised once.
///
/// ## Examples
///
/// ```gleam
/// // codemode.seam_caps(vet_policy.WorkspaceSeam)
/// //   == ["proc.run", "fs.read", "fs.list", "kv.get", "search.glob", …]
/// ```
///
pub fn seam_caps(seam: vet_policy.Seam) -> List(String) {
  case seam {
    vet_policy.WorkspaceSeam | vet_policy.OrchestrationSeam ->
      list.append(
        workspace_caps(),
        list.filter(orchestration.serviced_caps, fn(cap) {
          cap != artifact.emit_cap
        }),
      )

    // Phase 1 installs and compiles an extension; nothing dispatches one
    // yet, so no router services this seam and advertising a capability
    // would be a claim about a door that is not there. Written as its own
    // arm rather than folded into the workspace one, so phase 2 has to
    // change it deliberately.
    vet_policy.ExtensionSeam -> []

    // The resident seam services nothing by construction: a body admitted
    // under it reaches no capability at all, which is the whole of what
    // makes a harness-resident body safe to consider (#33).
    vet_policy.ResidentSeam -> []
  }
}

/// Collects list of serviced capabilities on workspace seam.
fn workspace_caps() -> List(String) {
  list.flatten([
    serviced_caps,
    workspace.serviced_caps,
    search_router.serviced_caps,
  ])
}

/// The capability names one seam's router services *on this host*: the
/// seam's own, plus one `mcp.<server>` per MCP server the layer
/// reached, the `notes.*` names where a blackboard door is wired, and the
/// `lsp.*` names where a language-server door is.
///
/// Read off the running layer rather than copied, for the reason
/// `seam_caps` is: the sentence the model is charged for on every
/// request must not be able to drift from the router that answers it.
///
/// ## Examples
///
/// ```gleam
/// // codemode.seam_caps_on(config, vet_policy.WorkspaceSeam)
/// //   == ["proc.run", "mcp.github"]
/// ```
///
pub fn seam_caps_on(config: Config, seam: vet_policy.Seam) -> List(String) {
  // The surface/seam pair selects the capability names this endpoint serves.
  let base = case config.surface, seam {
    Workspace, vet_policy.WorkspaceSeam -> workspace_caps()
    _, _ -> seam_caps(seam)
  }

  let caps = list.append(base, mcp_wiring.serviced_caps(seam_mcp(config, seam)))

  // Include notes capabilities only when this seam has an authorized notes service.
  let noted = case notes_on(config, seam) {
    None -> caps
    Some(_) -> list.append(caps, notes.serviced_caps)
  }

  // Add attention capabilities only when the host wired their closures.
  let noted = case attention_on(config, seam) {
    None -> noted
    Some(_) -> list.append(noted, codemode_attention.serviced_caps)
  }

  // Add the inference capability on the same condition as its import.
  let noted = case infer_for(config.infer, seam) {
    None -> noted
    Some(_) -> list.append(noted, infer.serviced_caps)
  }

  // Add evolution capability when enabled.
  let noted = case evolution_on(config, seam) {
    None -> noted
    Some(_) -> list.append(noted, codemode_evolution.serviced_caps)
  }

  // Add language server capabilities when enabled.
  let widened = case lsp_on(config, seam) {
    None -> noted
    Some(_) -> {
      let native = list.append(noted, codemode_lsp.serviced_caps)

      // Add observation snapshot cap when configured.
      case observation_on(config, seam) {
        None -> native
        Some(_) -> list.append(native, [codemode_observation.snapshot_cap])
      }
    }
  }

  // A host's own seam withdraws what it withholds or does not import, and
  // advertises its module's one capability.
  case host_on(config, seam) {
    None -> widened
    Some(layer) -> host_seam.serviced_caps(layer, widened)
  }
}

/// The pooled outstanding-effect cap one execution runs under. Above the
/// floor of two the satellite needs for itself, so a program can fan a few
/// capability calls out at once — sharing this cap and one deadline, which
/// is the point of pooling.
pub const default_outstanding = 6

/// The wall budget a `code_mode` call gets when it names none. A hermetic
/// build is tens of seconds before the program starts, so the default is
/// generous.
pub const default_within_ms = 300_000

/// The ceiling a call's `within_ms` is clamped to: where an operator would
/// rather abort than keep waiting.
pub const max_within_ms = 900_000

/// How long the hermetic build itself may take. Under `max_within_ms`, so
/// a build that hangs still leaves the execution's deadline to end it.
pub const default_build_timeout_ms = 180_000

/// How long to wait for a launched satellite to connect back to the cap
/// socket, and how long one capability call may take to settle.
pub const default_accept_timeout_ms = 30_000

/// How long one capability call may take to settle.
///
/// Must stay **above** every bound a serviced capability answers under,
/// so the capability's own bound is the one that fires and the program
/// reads that answer rather than silence. Two are pinned by tests in this
/// package: `client/mcp.default_call_timeout_ms` (60 s), and
/// `client/agency.default_config`'s `max_wait_ms` (300 s), the ceiling a
/// `strand.wait` is clamped to. Invert either and the host gives up
/// first — a `ServedHere` call it abandons is answered `unsettled` and
/// its worker killed, so every `wait` would trade a real answer for that
/// refusal, and the work behind it would be stopped half-done rather
/// than finished for nobody.
pub const default_call_timeout_ms = 600_000

/// Where an execution's directories are created, relative to the
/// workspace. Inside it, so the session base already makes it writable.
pub const work_directory = ".codemode"

/// Where a daemon binds code-mode cap sockets, relative to its state
/// root. Short, because every byte of `<state root>/run/<16 hex>/s` counts
/// against the 100-byte socket-path budget; the daemon creates it, mode
/// 0700, and every session base masks it (`client/serve`).
pub const runtime_directory = "run"

/// The name of the directory that holds a session's content-addressed
/// blobs, relative to the directory the host keeps that session's state in.
///
/// Stated once, here, and read by both the place that fills
/// `tool.Ctx.blob_root` (`client/serve`) and the place that fills
/// `Config.blob_root`. Two literals would be two stores the day one of
/// them moved, and an artifact id that resolves in one and not the other
/// is the worst shape that failure could take: it would look like a
/// missing artifact rather than like a misconfiguration.
///
/// The directory is outside the workspace. Only the harness writes it, and
/// a store inside the workspace had to be masked from every jail, which on
/// macOS made it unreachable (`ls -la` exited 1 and `git status` warned)
/// and on Linux put an empty mount in the user's checkout. `client/serve`
/// places it under the daemon's own state, which the state-root masks
/// already keep from every jail.
pub const blob_directory = "blobs"

/// Where earlier releases kept the blob store, relative to the workspace.
///
/// Nothing writes there any more. It is named so that `client/blobs` can
/// adopt what an existing workspace left behind, and so that
/// `client/worktree_diff` keeps those directories out of its untracked
/// listing.
pub const legacy_blob_directory = ".blobs"

/// The blob root for a host that has no state directory of its own: beside
/// the code-mode work directories, inside the workspace.
///
/// A daemon never uses this, because `client/serve` derives the root from
/// the session's state directory. It exists so that `default_config`, the
/// demo wiring and the tests agree on one place without each building the
/// path by hand.
///
/// ## Examples
///
/// ```gleam
/// assert codemode.default_blob_root("/work") == "/work/.codemode/blobs"
/// ```
///
pub fn default_blob_root(workspace: String) -> String {
  workspace <> "/" <> work_directory <> "/" <> blob_directory
}

/// The shipped configuration for a located toolchain: the vetting default,
/// the pooled budget, the timeouts, and a work root inside the workspace.
///
/// One place holds the numbers, so `serve` states none of them and a host
/// that wants different ones edits the record it is handed rather than
/// re-deriving the whole configuration.
///
/// ## Examples
///
/// ```gleam
/// // codemode.default_config(broker, clock, "/work", toolchain).work_root
/// //   == "/work/.codemode"
/// ```
///
pub fn default_config(
  broker broker: Broker,
  clock clock: Clock,
  workspace workspace: String,
  toolchain toolchain: Toolchain,
) -> Config {
  Config(
    broker:,
    clock:,
    entropy: token.production_entropy(),
    work_root: workspace <> "/" <> work_directory,
    // No runtime root of its own: a host that has one, the daemon, names
    // it with `sockets_under`.
    socket_root: None,
    seed_root: toolchain.seed_root,
    gleam_path: toolchain.gleam_path,
    erl_path: toolchain.erl_path,
    toolchain_path: toolchain_path(toolchain),
    host_mounts: toolchain_mounts(toolchain),
    surface: Workspace,
    strand_tools: None,
    fixed_deadline: None,
    wrap_router: fn(_request, router) { router },
    watch: None,
    notes: None,
    attention: None,
    infer: None,
    blob_root: default_blob_root(workspace),
    scratch: scratch.none(),
    // No scheduling plane by default, the same posture `scratch.none()`
    // and `mcp.none()` take: a host wires one deliberately, and
    // `client/serve` does when the operator's policy leaves the door
    // open.
    schedules: None,
    // No jobs plane by default either, and the calls refuse rather than
    // going unrouted — see the field's own doc for why the two planes
    // differ here.
    jobs: None,
    mcp: mcp_wiring.none(),
    // No language server by default: ADR-015 §6 has no built-in one, and
    // `cap/lsp` stays off every allowlist until a host wires a door.
    lsp: None,
    observation: None,
    // No evolution plane by default: it is opened after this configuration
    // exists, so `client/serve` installs the builder once the plane is up.
    evolution: None,
    // No host seam by default: Loom's own seams, unchanged.
    host: None,
    max_outstanding: default_outstanding,
    build_timeout_ms: default_build_timeout_ms,
    accept_timeout_ms: default_accept_timeout_ms,
    call_timeout_ms: default_call_timeout_ms,
    default_within_ms:,
    max_within_ms:,
  )
}

/// The located toolchain a code-mode execution needs on this host: the two
/// executables, the prepared build seed, and the install prefix each
/// executable belongs to.
///
/// The prefixes are here because a binary is not a toolchain. `erl` is a
/// launcher that resolves an ERTS `ROOTDIR` and loads an install tree of
/// `.beam` files, and `gleam` on a Homebrew host is a symlink into a
/// versioned cellar directory. Both worked only because the jail's base
/// view is the whole host bound read-only, so nobody ever had to say which
/// region the toolchain occupies. `protocol-change/020` replaces that base
/// view, and `codemode/launch.node_requirements` states these prefixes as
/// explicit mounts so a base that does not carry them refuses the launch by
/// name instead of producing an `erl` that cannot boot.
pub type Toolchain {
  Toolchain(
    gleam_path: String,
    erl_path: String,
    seed_root: String,
    /// The install prefix holding `gleam_path`. See `install_prefix`.
    gleam_prefix: String,
    /// The install prefix holding `erl_path` and the ERTS tree it loads.
    erl_prefix: String,
    /// Whether `gleam_path` is a symlink, which decides whether the
    /// prefix is mounted alongside the binary's own directory. See
    /// `GleamBinary` and `toolchain_mounts`.
    gleam_binary: GleamBinary,
  )
}

/// What `gleam_path` is on this host, which is the question
/// `toolchain_mounts` needs answered before it can name a region.
///
/// A prefix is the wrong region for `gleam`: a developer install puts the
/// binary in `~/.cargo/bin` or `~/.local/bin`, and mounting the prefix
/// read-only would put `~/.cargo/credentials.toml` inside every jailed
/// build. The binary's own directory is what the jail actually needs.
/// That is only true when the binary is really there, though, and on a
/// Homebrew host `/opt/homebrew/bin/gleam` is a link into a versioned
/// cellar directory outside its own `bin`. Nothing in `simplifile` reads
/// a link target and `read_link` would cost an `@external`, so the
/// symlink case falls back to the prefix, which contains both ends of a
/// relative link.
pub type GleamBinary {
  /// An ordinary file. Only its containing directory is mounted.
  GleamPlainFile

  /// A symlink. The install prefix is mounted as well, because the
  /// target cannot be resolved without reading the link.
  GleamSymlink
}

/// The capability names the shipped *default* router services — the ones
/// that become a jailed clearance. Published through the seam so the
/// tool's description tells the model the truth rather than a copy that
/// can drift from `satellite.default_router`.
///
/// This is not the whole workspace seam: `seam_caps` appends
/// `codemode/workspace.serviced_caps`, the harness-side arm, and
/// `seam_caps_on` appends one `mcp.<server>` per configured server. Three
/// routers, three lists, each read off its own module.
pub const serviced_caps = ["proc.run"]

// --- discovery -------------------------------------------------------------

/// Locates what this host needs to run code mode, or says what is missing
/// *and how to supply it*.
///
/// Three questions, each answered against the host rather than assumed:
/// where `gleam` is, where `erl` is, and whether there is a prepared build
/// seed at `seed_root` whose dependency table is byte-identical to the one
/// the compile service generates. The last is `seed.verify`, and it is the
/// interesting one: a seed prepared from a different table resolved a
/// different dependency graph, so building against it would pin something
/// other than what the compile service says it pins.
///
/// The first two used to be "is it on `PATH`", and that is what made code
/// mode absent from an unpacked release even though **the release ships
/// `erl` inside it** — `erts-<vsn>/bin/erl`, sitting in the tarball, never
/// on `PATH`. Both now ask `client/install` first; see `locate`.
///
/// A host that fails any of them registers no `code_mode` tool at all,
/// which is why this returns the reason: a tool definition is a cache
/// prefix paid on every request of every strand for the life of the
/// session, so advertising one that can only refuse is worse than
/// omitting it. What the boot prints therefore has to carry the whole
/// remedy, because it is the only thing anybody will ever see about it.
///
/// ## Examples
///
/// ```gleam
/// // let assert Error(reason) = codemode.discover("/nowhere")
/// ```
///
pub fn discover(seed_root: String) -> Result(Toolchain, String) {
  // The seed is expanded once, before anything reads it, so that the path
  // `seed.verify` stats and the path `toolchain_mounts` binds into the
  // jail are the same string. A `--codemode-seed /x/link/../seed` verified
  // as written and mounted as expanded would pass the boot check and then
  // mount a directory that need not exist.
  let seed_root = canonical(seed_root)

  use gleam_path <- result.try(locate(
    "gleam",
    beside: install.gleam_compiler(),
    remedy: "code mode compiles the model's program with it, so put `gleam` "
      <> "(>= 1.18) on PATH, or run the `bin/loomd` of a release built with "
      <> "the code-mode bundle, which ships one",
  ))
  use erl_path <- result.try(locate(
    "erl",
    beside: install.erl(),
    remedy: "code mode runs the compiled program in a jailed BEAM, so put "
      <> "`erl` (OTP >= 29) on PATH",
  ))
  use _verified <- result.try(
    seed.verify(seed_root, compile.default_dependencies())
    |> result.map_error(seed_remedy),
  )
  let located =
    Toolchain(
      ..toolchain(gleam_path:, erl_path:, seed_root:),
      gleam_binary: gleam_binary_kind(gleam_path),
    )
  use _layout <- result.try(erts_layout(located.erl_prefix, erl_path))
  Ok(located)
}

/// A `Toolchain` from the three paths, with each executable's install
/// prefix derived by `install_prefix`.
///
/// Separate from `discover` because it is pure: the derivation is a
/// function of the path text, and only the ERTS layout check `discover`
/// runs afterwards touches the filesystem. That split is what lets a test
/// state a host layout as three strings.
///
/// ## Examples
///
/// ```gleam
/// assert codemode.toolchain(
///   gleam_path: "/opt/homebrew/bin/gleam",
///   erl_path: "/usr/bin/erl",
///   seed_root: "/opt/seed",
/// ).erl_prefix == "/usr"
/// ```
///
pub fn toolchain(
  gleam_path gleam_path: String,
  erl_path erl_path: String,
  seed_root seed_root: String,
) -> Toolchain {
  Toolchain(
    gleam_path:,
    erl_path:,
    seed_root:,
    gleam_prefix: install_prefix(gleam_path),
    erl_prefix: install_prefix(erl_path),
    // Whether the binary is a link is a filesystem fact, and this
    // function asks the filesystem nothing. `discover` measures it and
    // replaces this; a caller assembling a host layout out of three
    // strings is describing an ordinary install.
    gleam_binary: GleamPlainFile,
  )
}

/// What `gleam_path` is on this host, measured once at discovery.
///
/// A path that cannot be stat'd reads as a plain file: the mount is
/// `MountRequired`, so a `gleam` that is not there refuses the dispatch
/// naming the directory, which is the sentence an operator can act on.
///
/// ## Examples
///
/// ```gleam
/// assert codemode.gleam_binary_kind("/nowhere/gleam")
///   == codemode.GleamPlainFile
/// ```
///
pub fn gleam_binary_kind(gleam_path: String) -> GleamBinary {
  case simplifile.is_symlink(gleam_path) {
    Ok(True) -> GleamSymlink
    Ok(False) | Error(_unreadable) -> GleamPlainFile
  }
}

/// The install prefix an executable belongs to: the parent of its `bin`
/// directory, and the parent of that again when the `bin` sits inside an
/// `erts-<version>` directory.
///
/// Three shapes, all measured rather than assumed. A distribution package
/// puts `erl` at `/usr/bin/erl` and its install tree at `/usr/lib/erlang`,
/// so the prefix is `/usr`. An OTP install rooted at `/usr/lib/erlang`
/// puts it at `/usr/lib/erlang/bin/erl`, so the prefix is
/// `/usr/lib/erlang`. A loom release ships `<root>/erts-<vsn>/bin/erl`
/// beside `<root>/lib`, and the emulator needs the whole root, so an
/// `erts-` component is climbed past. An executable not under a `bin`
/// directory at all keeps its containing directory, which is the most this
/// can say about a layout it does not recognize.
///
/// **The symlink is deliberately not followed**, and that is the one
/// surprising choice. Homebrew's `/opt/homebrew/bin/gleam` points at
/// `../Cellar/gleam/1.18.1/bin/gleam`, so resolving it would name the
/// cellar directory and leave the `bin` entry the `PATH` actually uses
/// outside the mount. The unresolved prefix contains both the symlink and
/// its target, because the link is relative and stays inside the prefix.
/// Following it would also cost an `@external`: nothing in `simplifile`
/// reads a link target, and `simplifile.resolve` is `filename:absname`,
/// which resolves `..` and not symlinks.
///
/// The price of not following links is that a `bin` reached through one
/// can name far too much: `/bin/erl` on a merged-usr host gives `/`, and a
/// symlinked `~/bin/gleam` gives the home directory. Such a prefix is not
/// repaired here; `clear_of` refuses it before it can reach a policy.
///
/// ## Examples
///
/// ```gleam
/// assert codemode.install_prefix("/usr/bin/erl") == "/usr"
/// ```
///
/// ```gleam
/// assert codemode.install_prefix("/opt/loom/erts-17.0.5/bin/erl")
///   == "/opt/loom"
/// ```
///
pub fn install_prefix(binary: String) -> String {
  let directory = filepath.directory_name(canonical(binary))

  // Strip bin directory and climb ERTS layout.
  case filepath.base_name(directory) {
    "bin" -> climb_erts(filepath.directory_name(directory))
    _other -> directory
  }
}

// An ERTS directory is not a prefix: the emulator inside it reads `lib`
// and `releases` from the root beside it, so a mount of `erts-<vsn>`
// alone would give the jail an `erl` that cannot boot.
fn climb_erts(prefix: String) -> String {
  case string.starts_with(filepath.base_name(prefix), "erts-") {
    True -> filepath.directory_name(prefix)
    False -> prefix
  }
}

/// Whether the derived prefix really holds an ERTS install tree, checked
/// in both of the layouts that exist in the wild: `<prefix>/lib/erlang`,
/// which is what a Debian or Ubuntu package and a Homebrew prefix have,
/// and an `erts-<version>` directory directly under the prefix, which is
/// what an OTP install root and a loom release have.
///
/// The derivation above is a heuristic over a path, so this is what keeps
/// it honest. A prefix that holds neither is a boot-time refusal naming
/// both the binary and the prefix, because the alternative is a jail that
/// mounts the wrong region and an `erl` that dies inside it with no
/// sentence anybody can act on.
fn erts_layout(prefix: String, erl_path: String) -> Result(Nil, String) {
  let packaged = simplifile.is_directory(prefix <> "/lib/erlang")

  // Check for packaged or rooted ERTS installation.
  let rooted =
    simplifile.read_directory(prefix)
    |> result.map(fn(entries) {
      list.any(entries, fn(entry) { string.starts_with(entry, "erts-") })
    })

  // Either supported Erlang installation layout must supply the runtime tree.
  case packaged, rooted {
    Ok(True), _ | _, Ok(True) -> Ok(Nil)
    _packaged, _rooted ->
      Error(
        "erl was found at "
        <> erl_path
        <> ", but its install prefix "
        <> prefix
        <> " holds neither lib/erlang nor an erts-<version> directory, so "
        <> "the jail cannot be told which region the emulator needs. Put "
        <> "`erl` on PATH from an ordinary OTP install, or run the "
        <> "`bin/loomd` of a release built with the code-mode bundle. No "
        <> "code_mode tool is registered.",
      )
  }
}

/// The filesystem regions a jailed satellite needs to exist inside its
/// jail: the ERTS install prefix, the directory holding `gleam`, and the
/// build seed, read-only.
///
/// All three are `MountRequired`, because the prefix derivation is a
/// heuristic (`install_prefix`) and a wrong one must refuse the dispatch
/// naming the path rather than produce a node that fails to boot. They are
/// read-only because nothing a satellite does writes to a toolchain: the
/// hermetic build has already run by then, and it runs in its own jail.
///
/// The socket, the token and the artifact's `.beam` directory are
/// deliberately not here, and `codemode/launch.node_requirements` says
/// why: they are per-execution paths, so no session base could carry the
/// same entries, and composition takes the meet by path.
///
/// One list serves two different jails today. The build jail needs
/// `gleam_prefix`, because it is what runs the compiler; the node needs
/// `erl_prefix` and the seed, and never runs `gleam`. Both get all three
/// because the base view is the whole host, so a region granted to a jail
/// that does not use it costs nothing beyond the grant. Under
/// `protocol-change/020` the base view is a minimal root and the two lists
/// separate, at which point the node's mounts drop `gleam_prefix`.
///
/// ## Examples
///
/// ```gleam
/// // codemode.toolchain_mounts(toolchain) |> list.map(fn(m) { m.path })
/// //   == ["/opt/homebrew", "/opt/homebrew", "/opt/loom/share/codemode-seed"]
/// ```
///
pub fn toolchain_mounts(toolchain: Toolchain) -> List(policy.Mount) {
  // The `gleam` region is the binary's own directory, not the prefix
  // above it: a prefix of `~/.cargo` or `~/.local` would put the
  // credentials and state beside the binary inside every jailed build.
  // The prefix comes back only for a symlink, whose target this cannot
  // read (`GleamBinary`).
  let gleam_regions = case toolchain.gleam_binary {
    GleamPlainFile -> [filepath.directory_name(canonical(toolchain.gleam_path))]
    GleamSymlink -> [
      filepath.directory_name(canonical(toolchain.gleam_path)),
      toolchain.gleam_prefix,
    ]
  }

  let wanted =
    [toolchain.erl_prefix, toolchain.seed_root, ..gleam_regions]
    |> list.unique
  wanted
  |> list.filter(fn(path) { !covered_by_another(path, wanted) })
  |> list.map(canonical)
  |> list.map(fn(path) {
    policy.Mount(
      path:,
      access: policy.MountReadOnly,
      requirement: policy.MountRequired,
    )
  })
}

// A mount inside another mount of the same list is the same region named
// twice: on a release the seed sits under the install root, and on a
// Homebrew host both executables share one prefix. The inner entry is
// dropped rather than kept, because the two would be nested binds whose
// order the emitters would have to agree on for no gain in what the jail
// can reach. Paths are already unique here, so a path never eliminates
// itself.
// A mount path is taken as written on both sides of the wire: neither
// `broker/policy.validate` nor the helper's decoder resolves one, and
// both refuse a `..` segment rather than invent a tie-break for two names
// of one region. Paths reach here from a `--codemode-seed` flag and from
// wherever `erl` was found, so the resolution happens once, here.
// `filepath.expand` is textual and resolves no symlink, which is what
// `install_prefix` wants: it fails only on a path that climbs above the
// root, and such a path is left as it was so that validation refuses it
// by name.
fn canonical(path: String) -> String {
  result.unwrap(filepath.expand(path), path)
}

fn covered_by_another(path: String, mounts: List(String)) -> Bool {
  list.any(mounts, fn(other) {
    other != path && policy.covers(root: other, path:)
  })
}

/// The toolchain back, or the sentence that refuses it, when one of its
/// read-only mounts would sit at or above one of `writable_roots` or over
/// the jail's fresh `/proc` and `/dev`.
///
/// The mounts are emitted after every grant (protocol-change/004's rule
/// 1a), so a toolchain region above a writable root lands on top of it
/// and the root comes out read-only in every jail carrying the mount.
/// Two ordinary hosts produce that region, both through `install_prefix`
/// taking the parent of a `bin` directory without resolving links. When
/// no `erl` sits beside the running ERTS, `locate` falls back to `PATH`,
/// and a merged-usr host whose `PATH` lists `/bin` before `/usr/bin` finds
/// `/bin/erl`; `/bin` is itself a link to `usr/bin`, so the prefix is
/// `/`, which `discover`'s ERTS check passes, because `//lib/erlang` is
/// `/usr/lib/erlang` through the same link. A `~/bin/gleam` that is a
/// symlink to a checkout's build keeps its prefix, and that prefix is the
/// home directory the workspace is usually under.
///
/// The prefix is refused here rather than repaired, and the safer choice
/// is the reason. Resolving the link would name a better region on both
/// hosts, but it needs a `read_link` nothing in the standard library
/// offers, and a resolved target can still be `/` or a home directory:
/// resolution improves the guess, while this check is what holds whatever
/// the guess was. Dropping the one offending mount would leave code mode
/// registered on a host where every launch is then refused by the meet,
/// which is the tool that can only refuse `discover` exists to avoid. And
/// admitting it refuses the whole boot: `protocol-change/057` rejects the
/// base, and before 057 a session base already failed on the blob-store
/// mask the mount also covered, naming the mask rather than the toolchain.
/// So the answer is the one
/// `discover` gives for a missing toolchain: no `code_mode` tool, and a
/// sentence saying which region, why, and what to change.
///
/// `/proc` and `/dev` are checked beside the writable roots because a
/// region covering either binds the host's copy back over the fresh one
/// the jail mounts, which is issue #37's confinement gap; only `/` covers
/// them, and it is refused even for a jail with no writable root at all.
///
/// ## Examples
///
/// ```gleam
/// // A merged-usr host with `/bin` first on PATH:
/// // codemode.toolchain(gleam_path: "/usr/bin/gleam", erl_path: "/bin/erl",
/// //   seed_root: "/opt/seed")
/// // |> codemode.clear_of(writable_roots: ["/work"])
/// //   == Error("code mode would mount / read-only …")
/// ```
///
pub fn clear_of(
  toolchain: Toolchain,
  writable_roots writable_roots: List(String),
) -> Result(Toolchain, String) {
  let guarded = list.append(fresh_regions, writable_roots)
  let shadowed =
    toolchain_mounts(toolchain)
    |> list.find_map(fn(mount) {
      list.find(guarded, fn(root) {
        policy.covers(root: mount.path, path: root)
      })
      |> result.map(fn(root) { #(mount.path, root) })
    })

  // Report error if a toolchain mount shadows a writable region.
  case shadowed {
    Error(Nil) -> Ok(toolchain)
    Ok(#(region, root)) -> Error(shadowing_refusal(toolchain, region, root))
  }
}

// The regions the helper mounts fresh inside every jail, which a
// read-only bind of the host above them would replace with the host's
// own. Only `/` covers either, and a toolchain region of `/` is refused
// even where the jail names no writable root.
const fresh_regions = ["/proc", "/dev"]

/// The refusal names the region, the path it would shadow, which of the
/// toolchain's paths the region was derived from, and the change that
/// avoids it. It is the only thing an operator will ever see about it,
/// because the tool it would have registered does not exist.
fn shadowing_refusal(
  toolchain: Toolchain,
  region: String,
  root: String,
) -> String {
  "code mode would mount "
  <> region
  <> " read-only for its toolchain ("
  <> region_source(toolchain, region)
  <> "), and that region contains "
  <> root
  <> ". Explicit mounts are applied after a jail's own roots, so every jail "
  <> "carrying it would see "
  <> root
  <> " read-only. The region is the parent of the `bin` directory the "
  <> "executable was found in, and a `bin` directly under `/` (a merged-usr "
  <> "`/bin` listed before `/usr/bin` on PATH) or under a home directory "
  <> "names all of it. Put the toolchain's own directory first on PATH — "
  <> "`/usr/bin` before `/bin`, or the directory a symlinked `gleam` points "
  <> "into — or, when the region is the build seed, pass a --codemode-seed "
  <> "that does not contain it. No code_mode tool is registered."
}

/// Which of the toolchain's paths a mount region came from. The regions
/// `toolchain_mounts` emits are exactly these four, canonicalized and with
/// nested entries dropped, so the fallback is never reached on a region
/// that list produced.
fn region_source(toolchain: Toolchain, region: String) -> String {
  [
    #(
      toolchain.erl_prefix,
      "the install prefix of `erl` at " <> toolchain.erl_path,
    ),
    #(canonical(toolchain.seed_root), "the build seed"),
    #(
      toolchain.gleam_prefix,
      "the install prefix of `gleam` at " <> toolchain.gleam_path,
    ),
    #(
      filepath.directory_name(canonical(toolchain.gleam_path)),
      "the directory holding `gleam` at " <> toolchain.gleam_path,
    ),
  ]
  |> list.key_find(region)
  |> result.unwrap("a toolchain region")
}

/// One executable of the code-mode toolchain: the copy shipped beside
/// this server if there is one, then `PATH`.
///
/// `beside` outranks `PATH` for both of the toolchain's executables, and
/// for `erl` it is not merely a fallback for releases. `install.erl()` is
/// the emulator of the ERTS *this VM is running*, and a satellite loads
/// `.beam` files the hermetic build produced against that same OTP —
/// whereas the first `erl` on `PATH` is whichever installation a shell
/// profile points at, which on a host with two OTPs is a coin flip.
///
/// The failure is one sentence naming both places that were looked and
/// the way out, because it is the only thing the operator will ever see:
/// there is no tool to fail later.
///
/// ## Examples
///
/// ```gleam
/// // codemode.locate("sh", beside: "/bin/sh", remedy: "…") == Ok("/bin/sh")
/// ```
///
pub fn locate(
  name: String,
  beside beside: String,
  remedy remedy: String,
) -> Result(String, String) {
  install.existing_file(beside)
  |> result.lazy_or(fn() { ffi_os.find_executable(name) })
  // map_error rather than replace_error: the message concatenates four
  // strings and is wanted on approximately no boots at all.
  |> result.map_error(fn(_nil) {
    name
    <> " is not beside this server at "
    <> beside
    <> " and not on PATH; "
    <> remedy
    <> ". No code_mode tool is registered."
  })
}

// `seed.verify` says exactly what is wrong with a seed and points at the
// one command that repairs a checkout's own. What it cannot know is that
// this server might be an unpacked release, where there is no checkout
// and no `make`, so the two other ways to supply a seed are added here —
// where `client/install` is in scope and the question "is this a
// release" is answerable.
/// Formats diagnostic remedy hint for build seed root.
fn seed_remedy(reason: String) -> String {
  reason
  <> " — or pass --codemode-seed <dir>. A release built with the code-mode "
  <> "bundle ships a prepared seed at "
  <> install.seed()
  <> ". No code_mode tool is registered."
}

/// A `PATH` for the hermetic build, built from where the executables were
/// actually found rather than guessed. `gleam build` shells out to `erl`,
/// so both directories have to be on it.
///
/// ## Examples
///
/// ```gleam
/// // codemode.toolchain_path(found) == "/usr/local/bin:/usr/bin:/bin"
/// ```
///
pub fn toolchain_path(toolchain: Toolchain) -> String {
  // Resolve directory of gleam prefix if symlink.

  // The binary kind decides whether its resolved directory must be included.
  let prefix_bin = case toolchain.gleam_binary {
    GleamSymlink -> [toolchain.gleam_prefix <> "/bin"]
    GleamPlainFile -> []
  }

  list.flatten([
    [directory_of(toolchain.gleam_path)],
    prefix_bin,
    [directory_of(toolchain.erl_path), "/usr/local/bin", "/usr/bin", "/bin"],
  ])
  |> list.unique
  |> string.join(":")
}

// --- the seam --------------------------------------------------------------

/// Builds the production seam: the closure `tools/codemode` calls, plus
/// the allowlist and the serviced capability names its description states.
///
/// ## Examples
///
/// ```gleam
/// // contributions.built_in(_, option.Some(codemode.seam(config)), ..)
/// ```
///
pub fn seam(config: Config) -> codemode_tool.CodeMode {
  codemode_tool.CodeMode(
    submit: fn(submission) {
      case submission {
        // The synchronous execution this host serves. The launch arm is
        // unreachable through the tool shell, which reads `background` to
        // decide what to ask for, but `submit` is total: a caller that
        // built its own `Launch` gets a refusal naming what happened
        // rather than a reinterpreted synchronous run.
        codemode_tool.Run(request) ->
          codemode_tool.Synchronous(execute(config, request))
        codemode_tool.Launch(_) ->
          codemode_tool.Admitted(Error(
            "this host serves no background executions",
          ))
      }
    },
    background: None,
    seams: offered_seams(config),
    default_within_ms: config.default_within_ms,
    max_within_ms: config.max_within_ms,
  )
}

/// What the tool may offer a model: exactly the seams this surface serves,
/// each carrying the allowlist `execute` will judge that seam's
/// submissions against and the capabilities its router will service. The
/// tool refuses anything else, so a model can never name a seam that would
/// arrive here unserved.
///
/// `surface_seams` is non-empty for every surface, so the fallback below
/// is unreachable; it is a workspace-seam offer rather than a panic
/// because a `code_mode` that vanished would be a worse answer to a bug
/// than one that serves the narrower of the two.
///
/// ## Examples
///
/// ```gleam
/// // let offers = codemode.offered_seams(config)
/// ```
pub fn offered_seams(config: Config) -> codemode_tool.Seams {
  let offers =
    list.filter_map(surface_seams(config.surface), fn(seam) {
      use named <- result.map(tool_seam(seam))
      seam_offer(config, seam, named)
    })

  // Return default seam or combined seam set.
  case offers {
    [] ->
      codemode_tool.one_seam(seam_offer(
        config,
        vet_policy.WorkspaceSeam,
        codemode_tool.WorkspaceSeam,
      ))
    [default, ..alternates] -> codemode_tool.Seams(default:, alternates:)
  }
}

/// Everything a seam offers, read off this host's running configuration:
/// the allowlist `execute` will judge that seam's submissions against,
/// the capabilities its router will service, and the module surfaces the
/// host generated rather than shipped.
fn seam_offer(
  config: Config,
  seam: vet_policy.Seam,
  named: codemode_tool.Seam,
) -> codemode_tool.SeamOffer {
  codemode_tool.SeamOffer(
    seam: named,
    allowed_imports: vet_policy.allowed_imports(seam_allowlist(config, seam)),
    serviced_caps: seam_caps_on(config, seam),
    extra_surfaces: list.append(
      mcp_wiring.surfaces(seam_mcp(config, seam)),
      host_surfaces(config, seam),
    ),
  )
}

/// The host module's surface, when this seam carries a host seam with one.
fn host_surfaces(config: Config, seam: vet_policy.Seam) -> List(String) {
  case host_on(config, seam) {
    None -> []
    Some(layer) -> host_seam.surfaces(layer)
  }
}

/// The host module's generated source, when this seam carries one.
fn host_generated(
  config: Config,
  seam: vet_policy.Seam,
) -> List(#(String, String)) {
  case host_on(config, seam) {
    None -> []
    Some(layer) -> host_seam.generated(layer)
  }
}

/// One seam in the vocabulary the tool speaks. `tools` cannot see
/// `codemode`, so the two `Seam` types are mirrors — the same arrangement
/// `Outcome` and `Enforcement` already use.
///
/// ## Examples
///
/// ```gleam
/// assert codemode.tool_seam(vet_policy.WorkspaceSeam)
///   == Ok(codemode_tool.WorkspaceSeam)
/// ```
///
/// ```gleam
/// assert codemode.tool_seam(vet_policy.ExtensionSeam) == Error(Nil)
/// ```
///
pub fn tool_seam(seam: vet_policy.Seam) -> Result(codemode_tool.Seam, Nil) {
  case seam {
    vet_policy.WorkspaceSeam -> Ok(codemode_tool.WorkspaceSeam)
    vet_policy.OrchestrationSeam -> Ok(codemode_tool.OrchestrationSeam)

    // The `code_mode` tool has no name for the extension seam, and the
    // absence is the point rather than a gap: an extension is dispatched
    // by the harness from an install record, never named by a model in a
    // `code_mode` call, so there is no seam here for a model to select.
    // A `Result` rather than a third mirrored variant keeps that fact in
    // the type, where a caller has to answer it.
    // The resident seam is not a `code_mode` seam either, and for a
    // stronger reason: nothing loads a resident body at all (#32).
    vet_policy.ExtensionSeam | vet_policy.ResidentSeam -> Error(Nil)
  }
}

/// And back: the seam a request named, in the pipeline's vocabulary.
///
/// ## Examples
///
/// ```gleam
/// assert codemode.vetting_seam(codemode_tool.WorkspaceSeam)
///   == vet_policy.WorkspaceSeam
/// ```
///
pub fn vetting_seam(seam: codemode_tool.Seam) -> vet_policy.Seam {
  case seam {
    codemode_tool.WorkspaceSeam -> vet_policy.WorkspaceSeam
    codemode_tool.OrchestrationSeam -> vet_policy.OrchestrationSeam
  }
}

/// Runs one submitted program end to end and reports what ran.
///
/// Total: every failure of every stage is a value in the `Execution` this
/// returns, including the two this module owns — a work directory that
/// cannot be created, and a report that never arrived.
///
/// ## Examples
///
/// ```gleam
/// // codemode.execute(config, request).result
/// ```
///
pub fn execute(
  config: Config,
  request: codemode_tool.Request,
) -> codemode_tool.Execution {
  // A seam this host does not serve, before anything is dispatched. The
  // tool shell has already refused one, so this is for a caller that
  // built its own `Request`: it must not be silently reinterpreted as the
  // seam the host does serve, in either direction — one way that is a
  // refusal naming an allowlist the submission never asked for, the other
  // a widening nobody chose.
  use <- bool.lazy_guard(
    when: !list.contains(
      surface_seams(config.surface),
      vetting_seam(request.seam),
    ),
    return: fn() { unserved(config.surface, request.seam) },
  )

  // Vetting is pure, so a rejected program must not create, clear, or even
  // validate an execution directory. The pipeline repeats this check because
  // its public seam accepts source rather than a `Vetted` value; keeping that
  // boundary intact preserves its compile-to-run guarantee.
  case
    vet.vet(request.source, seam_allowlist(config, vetting_seam(request.seam)))
  {
    vet.Rejected(rejections) -> vet_rejected_execution(rejections)
    vet.Passed(_vetted) -> execute_after_vetting(config, request)
  }
}

/// The filesystem-owning half of an execution. This is called only after the
/// submission has passed the same seam-specific policy the pipeline will use.
fn execute_after_vetting(
  config: Config,
  request: codemode_tool.Request,
) -> codemode_tool.Execution {
  let root = exec_root(config, request)
  let sockets = exec_socket_directory(config, request)

  // The socket check first: it is pure, and failing it after creating a
  // directory would leave one behind for an execution that never ran.
  // Both directories are this execution's alone, so removing them on the
  // way out of a failed preparation cannot touch another execution's.
  let prepared =
    check_socket_path(sockets)
    |> result.try(fn(_) { prepare_root(root) })
    |> result.try(fn(_) { prepare_root(sockets) })

  // Check if directories were successfully prepared.
  case prepared {
    Error(reason) -> {
      remove_execution_directories(root, sockets)
      codemode_tool.Execution(
        result: codemode_tool.CompileFailed(codemode_tool.WorkspaceSetupFailed(
          reason:,
        )),
        enforcement: nothing_dispatched(
          "the code-mode work directory could not be created, so nothing "
          <> "was dispatched",
        ),
        refusal: codemode_tool.NothingRefused,
        calls: call_record.empty(),
        edits: [],
        last_failure: None,
      )
    }
    Ok(Nil) -> {
      let #(now, _clock) = clock.read(config.clock)
      let deadline_ms =
        option.unwrap(config.fixed_deadline, now + request.within_ms)
      let shortfalls = process.new_subject()
      let execution =
        pipeline.execute(
          request.source,
          watching(
            exec_config(
              config,
              request,
              root,
              deadline_ms,
              widened_by: approved_grants(request),
            ),
            config.clock,
            host_mounts: config.host_mounts,
            reporting: shortfalls,
            until: deadline_ms,
          ),
        )

      // An approval retry can reuse this execution's coordinates. The
      // cleanup worker must own a different path before we return the
      // outcome. Launcher teardown retains its own socket obligations.
      build_cleanup.retire(config.socket_root, root, sockets)
      codemode_tool.Execution(
        result: translate(execution.outcome),
        enforcement: translate_enforcement(execution.enforcement),
        refusal: reported_refusal(shortfalls),
        calls: execution.calls,
        edits: execution.edits,
        last_failure: execution.last_failure,
      )
    }
  }
}

// Both directories one execution owns, removed independently and the
// socket directory first: `delete_all` stops at the first failure, and a
// build root that could not be removed must not leave the socket
// directory behind in the shared socket root.
fn remove_execution_directories(root: String, sockets: String) -> Nil {
  let _sockets = simplifile.delete(sockets)
  let _root = simplifile.delete(root)
  Nil
}

/// The pipeline's rejection translated before any execution resources exist.
/// These report strings match the pipeline because the observable result must
/// not depend on which side of the filesystem boundary performed the vet.
fn vet_rejected_execution(
  rejections: List(vet.Rejection),
) -> codemode_tool.Execution {
  codemode_tool.Execution(
    result: codemode_tool.VetRejected(list.map(rejections, rejection)),
    enforcement: codemode_tool.Enforcement(
      build: codemode_tool.Unreported(
        "vetting refused the program, so no build was dispatched",
      ),
      node: codemode_tool.Unreported(
        "vetting refused the program, so no node was launched",
      ),
    ),
    refusal: codemode_tool.NothingRefused,
    calls: call_record.empty(),
    edits: [],
    last_failure: None,
  )
}

// The grants an approved escalation attributed to *this* `code_mode`
// call, which is what an execution re-run under an approval is allowed to
// compose with.
//
// They ride the request rather than the surface because an approval
// widens one re-execution of one action, never a session: a grant list
// configured on the seam would outlive the call that was consented to.
// And they are not folded into `request.base_policy` on the way past,
// which would be a second widening path and would reach the hermetic
// build — `identity.widened_by` puts them on the run phase alone
// (`codemode/identity`, "The widening, and why it lives here").
//
// Two ways in, one destination. A call arrives carrying grants when the
// *driver* consumed an approval for it at clearance time (`Ctx.grants`,
// through `tools/codemode.request`); a call acquires them mid-flight when
// this module reported a refusal outward and a human answered, which
// `tools/codemode` appends to the same field before executing once more.
// Both are approvals attributed to this one call, so both compose in the
// same place.
fn approved_grants(request: codemode_tool.Request) -> List(Grant) {
  request.grants
}

// --- watching the stage a human can widen ----------------------------------

// The same execution configuration, with the satellite launcher wrapped
// so that a launch refused on *policy* is reported outward as a
// structured denial rather than only as the reason text the run settles
// with.
//
// Wrapping is the whole trick, and it is what keeps this honest. The
// pipeline flattens every refusal to prose on its way to the model — that
// is right for a model and useless for consent, because an approval
// grants `denial.wanted` and prose has no wanted. Rather than parse the
// prose back, or re-derive what the node asks for, the wrapper calls
// `launch`'s *own* public `node_requirements` against the spec the
// pipeline actually built and asks `policy.compose` the same question the
// launch asked. There is nothing here for the two to drift apart on: if
// the node's requirements change, this changes with them.
//
// **The launch, and only the launch.** The hermetic build clears on
// policy too, and it is deliberately unwatched. `identity.build_phase`
// drops this execution's grants before the build composes anything —
// grants apply *after* the meet, so one reaching the build would undo the
// offline, pinned property the build exists to have — so a build refused
// on policy is an operator's misconfiguration and no answer a human could
// give would change it. Filing that as a question would be filing a
// decision nobody can act on, and it would be inexact into the bargain:
// the build prepares its seed before it clears, so "the build failed and
// the base is narrow" is not the same statement as "the build was refused
// on policy". The model reads the build's verbatim reason in
// `CompileFailed` either way. A capability call refused inside a *running*
// program is unwatched for a different reason, argued in the module doc:
// by then the program has performed effects, and the one thing an
// approval buys is a re-execution.
/// Augments pipeline config with a watched launcher recording refusals.
fn watching(
  exec: pipeline.ExecConfig,
  session_clock: Clock,
  host_mounts host_mounts: List(policy.Mount),
  reporting shortfalls: Subject(codemode_tool.PolicyRefusal),
  until deadline_ms: Int,
) -> pipeline.ExecConfig {
  pipeline.ExecConfig(
    ..exec,
    launch: watched_launcher(
      exec.launch,
      session_clock,
      host_mounts,
      shortfalls,
      deadline_ms,
    ),
  )
}

/// The satellite launch, watched.
///
/// The composition is only run once the launcher has already refused.
/// That ordering costs nothing on a working execution and answers "was
/// policy the reason?" without a second oracle: `launch` composes `base ⊕
/// requirements ⊕ grants` before it binds a socket or spawns anything, so
/// a launch that failed *and* narrows is a launch that narrowed, and a
/// launch that failed on a socket it could not bind composes cleanly and
/// reports nothing.
///
/// A plain `case` rather than a `result.map_error`: the error arm reports
/// on a subject, and a combinator that reads like a rename is the last
/// place a side effect should be hiding (`docs/gleam-style.md` Part III,
/// "Where the lineage stops").
fn watched_launcher(
  launcher: satellite.Launcher,
  session_clock: Clock,
  host_mounts: List(policy.Mount),
  shortfalls: Subject(codemode_tool.PolicyRefusal),
  deadline_ms: Int,
) -> satellite.Launcher {
  fn(spec) {
    // Launch satellite and monitor for refusal errors.
    case launcher(spec) {
      Ok(connection) -> Ok(connection)
      Error(reason) -> {
        let #(now, _clock) = clock.read(session_clock)

        // Both variants named: a bare variable in the second arm would
        // be a catch-all whatever it is called, and a third kind of
        // refusal added later would start being reported here with
        // nobody having decided that it should be.

        // A refused launch reports policy shortfalls; a successful launch passes through unchanged.
        case launch_refusal(spec, host_mounts, now, reason, deadline_ms) {
          codemode_tool.NothingRefused -> Nil
          codemode_tool.RunRefused(..) as refused ->
            process.send(shortfalls, refused)
        }

        Error(reason)
      }
    }
  }
}

/// What composition would refuse this satellite launch for, if anything:
/// `RunRefused` carrying the exact grants that would satisfy it, or
/// `NothingRefused` when the session base already covers the node.
///
/// Public because it is the whole of the decision `watched_launcher`
/// makes, and the only part of it a test can hold still: a `LaunchSpec`
/// is a value, and the answer to "what does this base owe this node" is a
/// pure function of one.
///
/// `reason` is the launcher's own sentence, carried into the denial
/// verbatim so a human reads "the session base cannot host a satellite
/// node: environment variable LOOM_CAP_SOCK" rather than a paraphrase of
/// it. The wanted diff is never taken from a caller: it can only come
/// from `policy.wanted_grants` over the narrowings computed here, so
/// nothing can offer a human a diff of its own invention.
///
/// `policy.narrow_unenforceable` is deliberately not applied. The node
/// requires `NetworkOff`, composition takes the meet, and the downgrade
/// that rule performs downgrades no mode today — so it cannot fire here,
/// and applying it would invite the belief that
/// this is a second implementation of the broker's clearance rather than
/// a re-run of the one question the launch already asked.
///
/// ## Examples
///
/// ```gleam
/// // codemode.launch_refusal(spec, now, reason, deadline_ms)
/// //   == codemode_tool.RunRefused(denial:, deadline_ms:)
/// ```
///
pub fn launch_refusal(
  spec: satellite.LaunchSpec,
  host_mounts: List(policy.Mount),
  now_ms: Int,
  reason: String,
  deadline_ms: Int,
) -> codemode_tool.PolicyRefusal {
  let #(_effective, narrowings) =
    policy.compose(
      base: spec.base_policy,
      requirements: launch.node_requirements(spec, host_mounts:, now_ms:),
      grants: identity.grants(spec.identity),
    )

  // Return policy refusal if requirements cannot be met.
  case narrowings {
    [] -> codemode_tool.NothingRefused
    [_, ..] ->
      codemode_tool.RunRefused(
        denial: escalation.Denial(
          reason:,
          source: escalation.PolicyDenial,
          wanted: policy.wanted_grants(narrowings),
        ),
        deadline_ms:,
      )
  }
}

// What the watcher reported, or that nothing did.
//
// The receive is bounded at zero and that is not optimism. The wrapper
// runs on this very process — `satellite.run` calls the launcher from
// `dispatch_launch`, before it starts waiting on anything — so by the
// time `pipeline.execute` has returned, a report that was going to be
// made is already in this mailbox. Should the pipeline ever move the
// launch onto a process of its own, the report is simply lost and the
// refusal settles in band with no record raised, which is the direction
// every other failure in this seam falls.
//
// A subject rather than a return value because the launcher is a
// callback: its shape is the pipeline's contract and its return type has
// no room for anything but the connection. One report at most can arrive
// — a launch happens once per execution.
/// Reads received policy refusal from shortfalls subject if any.
fn reported_refusal(
  shortfalls: Subject(codemode_tool.PolicyRefusal),
) -> codemode_tool.PolicyRefusal {
  // The eager `unwrap` is right here: the fallback is a bare constructor
  // over nothing, so computing it on every execution costs a word.
  result.unwrap(
    process.receive(shortfalls, within: 0),
    codemode_tool.NothingRefused,
  )
}

/// Nothing started, and the reason names both the seam that was asked for
/// and the ones on offer. `StartFailed` rather than a vetting rejection
/// because the program was never judged at all: no allowlist was applied
/// to it, and saying one was would be the lie this whole path exists to
/// avoid.
fn unserved(
  surface: Surface,
  seam: codemode_tool.Seam,
) -> codemode_tool.Execution {
  let served =
    surface_seams(surface)
    |> list.filter_map(tool_seam)
    |> list.map(codemode_tool.seam_name)
    |> string.join(", ")
  codemode_tool.Execution(
    result: codemode_tool.RunFailed(codemode_tool.StartFailed(
      reason: "this host does not serve the "
      <> codemode_tool.seam_name(seam)
      <> " code-mode seam; it serves: "
      <> served,
    )),
    enforcement: nothing_dispatched(
      "the submission named a seam this host does not serve, so nothing "
      <> "was dispatched",
    ),
    refusal: codemode_tool.NothingRefused,
    calls: call_record.empty(),
    edits: [],
    last_failure: None,
  )
}

/// A fresh directory per execution. `delete` first because a directory
/// left by a previous execution under the same coordinates — a replayed
/// step, an interrupted run — must not have its stale contents join this
/// build.
///
/// Public because an extension dispatch stands up a satellite under the
/// same work root without compiling anything first
/// (`client/extension/dispatch`), and a second implementation of "make me
/// a clean execution directory" is a second answer to what a stale one
/// means.
///
/// ## Examples
///
/// ```gleam
/// // codemode.prepare_root("/w/.codemode/9f2b") == Ok(Nil)
/// ```
///
pub fn prepare_root(root: String) -> Result(Nil, String) {
  let _cleared = simplifile.delete(root)
  simplifile.create_directory_all(root)
  |> result.map_error(fn(error) {
    "could not create the code-mode work directory "
    <> root
    <> ": "
    <> simplifile.describe_error(error)
  })
}

/// An AF_UNIX socket the kernel will not bind is worth catching before a
/// directory exists, where the root that is too deep can be named in the
/// answer, rather than as an `einval` from `listen` three stages later.
///
/// `directory` is a socket directory (`socket_directory`), so its parent
/// is the socket root. Under a daemon that root is `<state root>/run` and
/// the workspace plays no part in the length; the refusal names the root,
/// because a shallower root is the only fix.
///
/// Public for the reason `prepare_root` is: the extension dispatch binds a
/// socket under the same root and must ask the same question in the same
/// place in the order.
///
/// ## Examples
///
/// ```gleam
/// // codemode.check_socket_path("/home/o/.loom/run/9f2b1c0ad3e45871")
/// //   == Ok(Nil)
/// ```
///
pub fn check_socket_path(directory: String) -> Result(Nil, String) {
  let path = socket_path(directory)

  // Verify socket path does not exceed maximum byte limit.
  case bit_array.byte_size(<<path:utf8>>) > max_socket_path_bytes {
    False -> Ok(Nil)
    True ->
      Error(
        "the code-mode cap socket would be "
        <> path
        <> ", which is longer than the "
        <> int.to_string(max_socket_path_bytes)
        <> " bytes a unix socket path may have; the socket root "
        <> filepath.directory_name(directory)
        <> " is too deep, so run the daemon with a shallower state root",
      )
  }
}

/// This execution's own directory: the build root, the `.beam` set and
/// the private token file live under it. The cap socket does not; it
/// lives in `socket_directory`, whose length does not depend on the
/// workspace (issue #611).
///
/// The name is a 64-bit FNV-1a digest of `{op_id, step_id, source_index}`
/// rendered as sixteen hex characters. The digest cannot carry a
/// separator, a dot segment or a space out of the work root the way a
/// step id could. The directory is removed when the execution settles,
/// and the artifact's `manifest_hash` remains the durable fingerprint of
/// what ran.
///
/// ## Why the source index is in the key
///
/// `{op_id, step_id}` is the **batch** identity the broker pools budget
/// on; `{op_id, step_id, source_index}` is the **execution** identity.
/// `code_mode` is `tool.Exclusive`, which forbids a concurrent *start* and
/// nothing more, so one batch may hold two `code_mode` calls at different
/// source indices that run back to back under one operation and one step.
/// Keyed on the pair, both would build in this same directory, bind this
/// same socket, and write this same token file — and the launcher's
/// janitor is an unlinked process that runs teardown *after* the host
/// dies, on ordinary exits too, so the first execution's cleanup could
/// unlink the second execution's live socket and token. `prepare_root`
/// begins with a recursive delete, which races the same janitor from the
/// other direction. The third field ends both races by construction.
///
/// `request.source_index` is filled from the dispatching `tool.Ctx` and
/// never from the model's arguments, so it is a coordinate the program
/// cannot state. No length prefixing is needed here (unlike
/// `agent.call_site_digest`): there are exactly three fields, in a fixed
/// order, and the last is an integer rendering that cannot contain the
/// separator. The socket directory is keyed on the same triple for the
/// same reason (`socket_directory`).
///
/// ## Examples
///
/// ```gleam
/// // codemode.exec_root(config, request) == "/work/.codemode/9f2b1c0ad3e45871"
/// ```
///
pub fn exec_root(config: Config, request: codemode_tool.Request) -> String {
  work_root(
    config,
    op_id: request.op_id,
    step_id: request.step_id,
    source_index: request.source_index,
  )
}

/// The same directory, named from the three coordinates directly.
///
/// Public and separate from `exec_root` because an extension dispatch has
/// a `tool.Ctx` rather than a `codemode_tool.Request` and needs the very
/// same digest: an extension tool call and a `code_mode` call in one
/// assistant message are two executions at two source indices, and it is
/// this one keying rule that stops them sharing a directory, a socket and
/// a token file. Two implementations of it would be two chances to
/// collide.
///
/// ## Examples
///
/// ```gleam
/// // codemode.work_root(config, op_id:, step_id: "turn-4", source_index: 0)
/// ```
///
pub fn work_root(
  config: Config,
  op_id op_id: OpId,
  step_id step_id: String,
  source_index source_index: Int,
) -> String {
  config.work_root
  <> "/"
  <> digest(
    ids.op_id_to_string(op_id)
    <> "\n"
    <> step_id
    <> "\n"
    <> int.to_string(source_index),
  )
}

/// The work root a session-lived extension host runs under.
///
/// Keyed on the extension's name rather than on `{op_id, step_id,
/// source_index}`, because a host outlives every one of those: it is
/// launched on an extension's first use and reaped at session end, and its
/// socket and token file have to stay where they were put for the whole of
/// that. Two extensions get two roots; one extension gets one, whichever
/// call happened to start it.
///
/// ## Examples
///
/// ```gleam
/// // codemode.host_root(config, "web_search") != codemode.work_root(...)
/// ```
///
pub fn host_root(config: Config, extension extension: String) -> String {
  config.work_root <> "/" <> digest("host\n" <> extension)
}

/// The directory one execution's cap socket is bound in: a sixteen-hex
/// name under the socket root (`Config.socket_root`, or `work_root` when
/// the host names none).
///
/// ## Why it is not the execution directory
///
/// An AF_UNIX path is limited to 104 bytes on macOS and 108 on Linux, and
/// the execution directory is inside the workspace, so a socket there
/// failed in any workspace deeper than about 60 bytes (issue #611). Under
/// the daemon the socket root is `<state root>/run`, and the socket path
/// is that root plus nineteen bytes whatever the workspace is. The build
/// root and the token file stay in the execution directory: neither has a
/// length limit, and the token file is the credential, which stays where
/// the session base already confines it.
///
/// ## Why the key is the execution triple plus the work root
///
/// Uniqueness per execution is what keeps issue #87 closed: the launcher's
/// janitor unlinks the socket after the host dies, asynchronously, and
/// `prepare_root` begins with a recursive delete, so two executions that
/// shared this directory could remove each other's live socket. Keying on
/// `{op_id, step_id, source_index}` gives each execution its own, exactly
/// as `exec_root` does. The work root joins the key because one socket
/// root serves every workspace the daemon hosts, where `exec_root` is
/// already separated by the workspace path. It is length-prefixed, so no
/// work root can end in a string that makes two keys equal.
///
/// ## Examples
///
/// ```gleam
/// // codemode.socket_directory(config, op_id:, step_id: "turn-4", source_index: 0)
/// //   == "/home/o/.loom/run/3c61d0b2a9e4f718"
/// ```
///
pub fn socket_directory(
  config: Config,
  op_id op_id: OpId,
  step_id step_id: String,
  source_index source_index: Int,
) -> String {
  under_socket_root(
    config,
    ids.op_id_to_string(op_id)
      <> "\n"
      <> step_id
      <> "\n"
      <> int.to_string(source_index),
  )
}

/// The socket directory for a session-lived extension host, keyed as
/// `host_root` is: on the extension's name, within one work root.
///
/// ## Examples
///
/// ```gleam
/// // codemode.host_socket_directory(config, "web_search")
/// //   != codemode.host_root(config, "web_search")
/// ```
///
pub fn host_socket_directory(
  config: Config,
  extension extension: String,
) -> String {
  under_socket_root(config, "host\n" <> extension)
}

/// One naming rule for both kinds of socket directory, so an execution's
/// and an extension host's can only differ by their key. The prefixes
/// differ too ("sock" against "host"), which keeps the two key spaces
/// apart even for an extension whose name reads like a coordinate.
fn under_socket_root(config: Config, key: String) -> String {
  socket_root(config)
  <> "/"
  <> digest(
    "sock\n"
    <> int.to_string(string.byte_size(config.work_root))
    <> ":"
    <> config.work_root
    <> "\n"
    <> key,
  )
}

// The socket root this configuration binds under. The eager `unwrap` is
// right: the fallback is a field that is already computed.
fn socket_root(config: Config) -> String {
  option.unwrap(config.socket_root, config.work_root)
}

/// Determines the socket directory path for an execution.
/// The socket directory for one `code_mode` request.
/// Resolves the directory used for execution sockets under the configured root.
fn exec_socket_directory(
  config: Config,
  request: codemode_tool.Request,
) -> String {
  socket_directory(
    config,
    op_id: request.op_id,
    step_id: request.step_id,
    source_index: request.source_index,
  )
}

/// The session base with one socket directory made reachable, for the
/// jail of the satellite that connects to it and for no other.
///
/// Two changes, and only these two:
///
/// - `directory` becomes a readable root, so a session with workspace-only
///   reads can still reach the socket. Under the default host reads it is
///   already covered, and the extra root changes nothing.
/// - A protected entry is dropped only when it lies inside `root` (the
///   socket root) and covers `directory`. The daemon masks
///   `<state root>/run` from every jail (`client/serve`), and `protected`
///   is the policy's only subtractive verb: no grant or root can reopen a
///   path under a mask, so the satellite's own base has to be derived
///   without it. A mask above the socket root, such as an operator's mask
///   of the whole state root, is kept, and the launch then refuses in band
///   because the socket is unreachable.
///
/// Every other jail in the session is built from the base unchanged and
/// keeps the mask, which stops it listing the socket root on both
/// platforms and connecting to a socket there under bubblewrap. Seatbelt
/// allows unix-socket connects by path whatever the file rules say, so on
/// macOS the digest name, which no jail can list, is the barrier. What
/// the satellite gains is the socket root: its own
/// directory, and under host reads the other socket directories beside
/// it. Those hold sockets and nothing else; a socket accepts a connection
/// only with its execution's token, which stays in that execution's
/// directory in its workspace.
///
/// ## Examples
///
/// ```gleam
/// // codemode.reaching_socket(base, under: "/h/.loom/run",
/// //   directory: "/h/.loom/run/3c61d0b2a9e4f718")
/// ```
///
pub fn reaching_socket(
  base: SandboxPolicy,
  under root: String,
  directory directory: String,
) -> SandboxPolicy {
  policy.SandboxPolicy(
    ..base,
    readable_roots: list.unique(list.append(base.readable_roots, [directory])),
    protected: list.filter(base.protected, fn(entry) {
      !{
        policy.covers(root:, path: entry)
        && policy.covers(root: entry, path: directory)
      }
    }),
  )
}

/// `reaching_socket` for the socket root this configuration binds under.
///
/// ## Examples
///
/// ```gleam
/// // codemode.reaching_socket_of(config, base, directory)
/// ```
///
pub fn reaching_socket_of(
  config: Config,
  base: SandboxPolicy,
  directory: String,
) -> SandboxPolicy {
  reaching_socket(base, under: socket_root(config), directory:)
}

/// The cap-channel socket in a socket directory. One character, so the
/// directory's own name is most of what the path spends past its root.
///
/// ## Examples
///
/// ```gleam
/// assert codemode.socket_path("/h/.loom/run/9f2b") == "/h/.loom/run/9f2b/s"
/// ```
///
pub fn socket_path(directory: String) -> String {
  directory <> "/s"
}

/// The longest cap-socket path this wiring will attempt.
///
/// The kernel's `sun_path` is 108 bytes including its terminator on Linux
/// and 104 on macOS; a few bytes of margin under the smaller of the two
/// turns an opaque `einval` from `listen` into a worded refusal that names
/// the real problem: the socket root sits too deep.
pub const max_socket_path_bytes = 100

// FNV-1a 64 over the key's codepoints, rendered as sixteen lowercase hex
// characters. A path-naming digest, not a security primitive: nothing is
// authenticated by it, and a collision would only mean two executions
// sharing a directory — which is why the key is the triple that is
// already unique per execution.
/// Computes FNV-1a 64-bit hex digest for socket naming.
fn digest(key: String) -> String {
  key
  |> string.to_utf_codepoints
  |> list.fold(fnv_offset_basis, fn(hash, point) {
    let mixed =
      int.bitwise_exclusive_or(hash, string.utf_codepoint_to_int(point))
    int.bitwise_and(mixed * fnv_prime, mask_64)
  })
  |> int.to_base16
  |> string.lowercase
  |> string.pad_start(to: 16, with: "0")
}

const fnv_offset_basis = 14_695_981_039_346_656_037

const fnv_prime = 1_099_511_628_211

const mask_64 = 18_446_744_073_709_551_615

/// The pipeline configuration for one execution: the vetting policy, the
/// hermetic build, the pooled identity and budget, the satellite host, and
/// the production launcher.
///
/// Public because the identity threading is the property worth pinning in
/// a test: one `ExecIdentity` is minted here from the caller's own
/// coordinates, and both stages derive their phase from it rather than
/// being handed coordinates of their own.
///
/// The build shares the run's ledger. Production has always built under
/// the unsuffixed step id, so this is today's behaviour spelled in the
/// type rather than a change: `with_own_build_ledger` is the e2e's
/// deliberate split, not the default.
///
/// `widened_by` is the approval this execution carries, and it goes onto
/// the same identity for the same reason the budget does — one threaded
/// value, phases derived from it, nowhere for a caller to write a second.
/// The run phase composes them; the hermetic build never sees them
/// (`codemode/identity`, "The widening, and why it lives here"). Passing
/// `[]` is an unapproved execution and is exactly as wide as this
/// pipeline has always been.
///
/// ## Examples
///
/// ```gleam
/// // identity.ledger_keys(exec_config(c, r, root, ms).identity)
/// //   == [#(r.op_id, r.step_id)]
/// ```
///
pub fn exec_config(
  config: Config,
  request: codemode_tool.Request,
  root: String,
  deadline_ms: Int,
  widened_by grants: List(Grant),
) -> pipeline.ExecConfig {
  let config = Config(..config, fixed_deadline: Some(deadline_ms))
  let pooled = pooled_budget(config, deadline_ms)
  let sockets = exec_socket_directory(config, request)

  // The satellite's base, and only the satellite's, reaches this one
  // socket directory. The build's base is derived separately
  // (`build_config`) and never reaches the socket root.
  let base_policy =
    reaching_socket_of(config, execution_policy(request.base_policy), sockets)
  let seam = vetting_seam(request.seam)
  pipeline.ExecConfig(
    vet_policy: seam_allowlist(config, seam),
    compile: compile.CompileConfig(
      build_root: root,
      dependencies: compile.default_dependencies(),
      // The whole table this host generated; `pipeline.execute` narrows
      // it to the vetted program's own imports before a byte is
      // written, so a configured server a program never names costs it
      // no build time at all.
      generated: list.append(
        mcp_wiring.generated(seam_mcp(config, seam)),
        host_generated(config, seam),
      ),
      build: build.builder(build_config(config, request)),
    ),
    broker: config.broker,
    identity: identity.for_execution(
      op_id: request.op_id,
      step_id: request.step_id,
      budget: pooled,
    )
      |> identity.widened_by(grants:),
    satellite: satellite.SatelliteConfig(
      base_policy:,
      demand: request.demand,
      // The program's own children inherit the driver's constructed
      // environment, not the build's: what a program shells out to is the
      // agent's toolchain, the same one `bash` would reach.
      env: request.env,
      cwd: request.workspace,
      cap_socket_path: socket_path(sockets),
      entropy: config.entropy,
      clock: config.clock,
      write_token_file: satellite.private_token_writer(root <> "/token"),
      unlink_token_file: satellite.unlink_token_file,
      router: config.wrap_router(request, surface_router(config, request)),
      // The strand's tool list, asked in the call's worker. Bound to the
      // dispatching strand and call index, never to anything the program
      // names.
      precheck: watched_precheck(config, request),
      settled: case config.watch {
        Some(watch) -> watch.settled(request)
        None -> satellite.unwatched
      },
      ceilings: surface_ceilings(config, request),
      call_timeout_ms: config.call_timeout_ms,
    ),
    launch: launch.launcher(launch.LaunchConfig(
      broker: config.broker,
      clock: config.clock,
      erl_path: config.erl_path,
      host_mounts: config.host_mounts,
      demand: request.demand,
      accept_timeout_ms: config.accept_timeout_ms,
    )),
  )
}

/// The check each call of a program runs in its own worker: the strand's tool
/// list, and around it the watcher's, which hears of a refusal and can refuse a
/// call it was not able to write down.
fn watched_precheck(
  config: Config,
  request: codemode_tool.Request,
) -> satellite.Precheck {
  // A host with no messaging plane has no tool list to hold a program to.
  let gate = case config.strand_tools {
    Some(holds) ->
      tool_gate.precheck(holds, request.strand, request.source_index)
    None -> satellite.no_precheck
  }

  // The watcher goes around the gate, since it records the gate's refusals.
  case config.watch {
    Some(watch) -> watch.admit(request, gate)
    None -> gate
  }
}

// The capability router one execution runs behind, and the strand every
// Agency call it makes is judged as.
//
// The strand comes from the request — which `tools/codemode.request`
// filled from the dispatching `Ctx` and never from the model's arguments
// — so a program cannot claim to be another strand, and the addressing
// rule the Agency enforces stays enforceable.
//
// An Agency-backed host composes the same full router for either model
// selection. A host without an Agency keeps the effect-only router and
// allowlist. The request supplies caller coordinates, never authority.
/// Composes capability router for requested seam surface.
fn surface_router(
  config: Config,
  request: codemode_tool.Request,
) -> satellite.CapRouter {
  let owned =
    owner_calls(
      owner_arms(config, vetting_seam(request.seam)),
      emit: emitting(fs.real_filesystem(), config.blob_root, config.entropy),
      strand: request.strand,
      source_index: request.source_index,
      over: workspace_router(config, request),
    )

  // Add evolution router if enabled.
  let evolved = case evolution_on(config, vetting_seam(request.seam)) {
    None -> owned
    Some(build) ->
      codemode_evolution.routing(
        build(evolution_context(config, request)),
        over: owned,
      )
  }

  // The host's arm is outermost, so a withheld name is refused before any
  // door that would answer it is reached. A host tool runs under the same
  // rebuilt context an evolution operation does.
  case host_on(config, vetting_seam(request.seam)) {
    None -> evolved
    Some(layer) ->
      host_seam.routing(
        layer,
        holds: config.strand_tools,
        ctx: evolution_context(config, request),
        strand: request.strand,
        source_index: request.source_index,
        over: evolved,
      )
  }
}

/// The dispatching `tool.Ctx` an evolution operation runs under, rebuilt from
/// the request and this host. Every coordinate comes from the request the
/// `code_mode` tool filled from its own `Ctx`, never from the program. The
/// clearance runner is the session's broker, so a candidate snapshot is jailed
/// exactly as the direct tool's was. The raise seam refuses where the direct
/// tool would have asked: an approval inside a running program costs a whole
/// re-execution (the code-mode approval model), so the program reads the
/// refusal and the model re-submits with the approval consumed.
fn evolution_context(
  config: Config,
  request: codemode_tool.Request,
) -> tool.Ctx {
  tool.Ctx(
    workspace: request.workspace,
    strand: request.strand,
    op_id: request.op_id,
    step_id: request.step_id,
    source_index: request.source_index,
    base_policy: request.base_policy,
    directory_access: request.directory_access,
    grants: request.grants,
    demand: request.demand,
    env: request.env,
    clock: config.clock,
    filesystem: fs.real_filesystem(),
    blob_root: config.blob_root,
    clear_call: tool.broker_runner(
      broker: config.broker,
      waiting: evolution_clearance_ms,
    ),
    raise_refusal: tool.no_raise(),
    observe_output: request.observe_output,
  )
}

// How long a snapshot's jailed clearance may wait on the broker, the bound
// the session's own tool context uses.
const evolution_clearance_ms = 30_000

/// The capability arms whose state lives with the session's owner rather
/// than beside the checkout: the Agency behind `strand.*`, the blackboard
/// behind `notes.*`, the scheduling door behind `schedule.*` and the MCP
/// layer behind `mcp.*`.
///
/// They are read off an `OwnerSide` once, by `owner_arms`, and every router
/// below is built from this value rather than from the fields it came from.
/// That is what lets the same arms be composed in two places. A workspace on
/// the owner's machine composes them into the execution's own router. A
/// workspace elsewhere has the owner compose them to answer
/// `owner_answering`, and its executor routes the names in
/// `cap_placement.owner_caps` there instead.
pub type OwnerArms {
  OwnerArms(
    /// The Agency `strand.*` answers over, or `None` on a host with no
    /// messaging plane.
    agency: Option(Agency),
    /// The blackboard `notes.*` answers over, when the seam admits it.
    notes: Option(notes.Door),
    /// The attention door `attention.*` answers over, when the seam admits it.
    attention: Option(codemode_attention.Door),
    /// The model `infer.ask` answers over, when the seam admits it.
    infer: Option(infer.Door),
    /// The scheduling door `schedule.*` answers over, or `None` when the
    /// operator shut it.
    schedules: Option(scheduleseam.Door),
    /// The MCP servers `mcp.<server>` answers over.
    mcp: McpLayer,
  )
}

/// The doors a session's owner answers code mode from, apart from any
/// workspace.
///
/// A `Config` holds these beside a broker, a toolchain and a work root, none
/// of which the owner of a workspace on another node has. This record is the
/// part of the `Config` that the owner's arms read, so that the owner can be
/// built without the rest.
pub type OwnerSide {
  OwnerSide(
    /// Which seams the owner serves, and the Agency behind `strand.*`.
    surface: Surface,
    /// The blackboard door behind `notes.*`.
    notes: Option(notes.Door),
    /// The attention door behind `attention.*`.
    attention: Option(codemode_attention.Door),
    /// The model behind `infer.ask`.
    infer: Option(infer.Door),
    /// The scheduling door behind `schedule.*`.
    schedules: Option(scheduleseam.Door),
    /// The MCP servers behind `mcp.<server>`.
    mcp: McpLayer,
    /// The six governed-evolution operations, built for one owner-bound call,
    /// or `None` on an owner that answers none. The builder is given the call's
    /// coordinates and nothing else, because the owner has no checkout; the
    /// workspace seam alone is offered them, as on a local session.
    evolution: Option(
      fn(owner_services.OwnerCapCall) -> codemode_evolution.Door,
    ),
    /// The host's own seam, and the clock its tools run under, or `None` for
    /// Loom's seams. On an owner it does two things: it answers the host
    /// module's calls from the host's tools, and it refuses an owner-bound
    /// call whose module the seam does not admit, which is what holds the
    /// seam against an executor that ignores it.
    host: Option(OwnerHost),
  )
}

/// A host seam as an owner answers it: the layer, the session's clock, which
/// the host's tools read through their context, and the strand's tool-list
/// check.
///
/// `holds` is carried here rather than read off the surface because an owner
/// that serves the workspace seam alone has a surface with no Agency, while a
/// local session of the same choice still asks `holds` for every seam
/// (`serving` fills `strand_tools` regardless). A host call must be held to
/// the strand's tools on both paths, so the owner is handed the check
/// directly.
pub type OwnerHost {
  OwnerHost(
    layer: host_seam.Layer,
    clock: Clock,
    holds: Option(fn(Caller, String) -> Result(Nil, Refusal)),
  )
}

/// Reads the owner's side off a host configuration.
///
/// ## Examples
///
/// ```gleam
/// // codemode.owner_side(config).schedules
/// ```
///
pub fn owner_side(config: Config) -> OwnerSide {
  OwnerSide(
    surface: config.surface,
    notes: config.notes,
    attention: config.attention,
    infer: config.infer,
    schedules: config.schedules,
    mcp: config.mcp,
    evolution: None,
    host: option.map(config.host, OwnerHost(
      _,
      config.clock,
      config.strand_tools,
    )),
  )
}

/// The owner's side for a session whose workspace is on another node.
///
/// It is what `serving` and `over_schedules` put into a `Config`, without a
/// `Config`: the seams the operator chose, the Agency they route onto, the
/// blackboard on the Agency's own note and scan functions, and the
/// scheduling door. Its MCP layer is empty: the caller that runs MCP servers
/// for the session sets `mcp` to that layer, as `serve.assemble_in` does with
/// the servers this daemon runs for a workspace on an executor.
///
/// ## Examples
///
/// ```gleam
/// // codemode.owner_serving(codemode.BothSeams, agency_seam, schedule_door)
/// ```
///
pub fn owner_serving(
  seams: Seams,
  over agency: Agency,
  schedules schedules: Option(scheduleseam.Door),
) -> OwnerSide {
  OwnerSide(
    surface: surface_of(seams, agency),
    notes: Some(notes.Door(put: agency.note, scan: agency.notes)),
    attention: None,
    infer: None,
    schedules:,
    mcp: mcp_wiring.none(),
    evolution: None,
    host: None,
  )
}

/// The same owner side, answering `attention.*` with the closures the `ask`
/// and `notice` tools hold.
///
/// ## Examples
///
/// ```gleam
/// // codemode.owner_serving(codemode.BothSeams, agency_seam, schedule_door)
/// // |> codemode.owner_attending(over: attention.seam(wiring))
/// ```
///
pub fn owner_attending(
  side: OwnerSide,
  over seam: tool_attention.Attention,
) -> OwnerSide {
  OwnerSide(..side, attention: Some(door_of(seam)))
}

/// Reads the owner-bound arms off the configuration for one seam.
///
/// ## Examples
///
/// ```gleam
/// // codemode.owner_arms(config, vet_policy.WorkspaceSeam).schedules
/// ```
///
pub fn owner_arms(config: Config, seam: vet_policy.Seam) -> OwnerArms {
  arms_of(owner_side(config), seam)
}

// The arms one seam sees. `strand.*` follows the surface alone. The
// blackboard and the MCP layer also follow the seam, because the extension
// and resident seams reach neither.
/// Selects owner capability arms according to session side and seam.
fn arms_of(side: OwnerSide, seam: vet_policy.Seam) -> OwnerArms {
  OwnerArms(
    agency: case side.surface {
      Workspace -> None
      Orchestration(agency:, ..) | Both(agency:, ..) -> Some(agency)
    },
    notes: notes_for(side.notes, seam),
    attention: attention_for(side.attention, seam),
    infer: infer_for(side.infer, seam),
    schedules: side.schedules,
    mcp: mcp_for(side.mcp, seam),
  )
}

// `strand.*` and `notes.*` composed over `inner`, for one caller. The strand
// arm answers the Agency's names except the artifact emitter, which is a
// workspace write and falls through; the notes arm wraps whatever is
// beneath, so a blackboard call never reaches the strand arm.
//
// `emit` is the artifact writer the strand router is built with. Nothing
// calls it here, because `report.emit` falls through, but the router takes
// one and the caller says whose blob store it would have been.
/// Attaches Agency and notes routers if present in owner arms.
fn owner_calls(
  arms: OwnerArms,
  emit emit: artifact.Emit,
  strand strand: String,
  source_index source_index: Int,
  over inner: satellite.CapRouter,
) -> satellite.CapRouter {
  // Wrap inner router with orchestration router if agency is available.
  let router = case arms.agency {
    None -> inner
    Some(agency) -> {
      let strand_router =
        orchestration.router(orchestration.Orchestration(
          agency:,
          strand:,
          source_index:,
          emit:,
          emit_ceiling: artifact.default_emit_ceiling,
        ))
      fn(call: satellite.CapRequest) {
        case
          list.contains(orchestration.serviced_caps, call.cap)
          && call.cap != artifact.emit_cap
        {
          True -> strand_router(call)
          False -> inner(call)
        }
      }
    }
  }

  // Wrap router with the attention router if its door is available.
  let router = case arms.attention {
    None -> router
    Some(door) ->
      codemode_attention.routing(door, strand, source_index, over: router)
  }

  // Wrap router with the inference router if this session has a model to ask.
  let router = case arms.infer {
    None -> router
    Some(door) -> infer.routing(door, over: router)
  }

  // Wrap router with notes router if notes door is available.
  case arms.notes {
    None -> router
    Some(door) -> notes.routing(door, strand, source_index, over: router)
  }
}

/// Answers one owner-bound capability call from plain data, composing the
/// owner's arms for it and running the plan they return.
///
/// This is the function behind `OwnerServices.capability`. A workspace that
/// is not in this VM cannot hold the Agency, the blackboard door, the
/// scheduling door or the MCP clients, so its executor sends the call here
/// and gets the outcome back. The routers are the ones an execution composes
/// locally (`owner_calls`, the workspace seam's `schedule.*` arm and
/// `mcp_wiring.routing`), so the two paths answer from one definition.
///
/// A router for a name this side does not own would be wrong to answer, so
/// the chain ends in a denial rather than in the default router, and a plan
/// which asks for a jailed process is refused: the owner has no helper to
/// clear one into.
///
/// ## Examples
///
/// ```gleam
/// // codemode.owner_capability(config)(owner_services.OwnerCapCall(
/// //   strand: "main", op_id:, step_id: "turn-1:tools", source_index: 0,
/// //   seam: vet_policy.OrchestrationSeam, cap: "strand.roster",
/// //   args: msgpack.MapValue([]), ordinal: 0))
/// ```
///
pub fn owner_capability(
  config: Config,
) -> fn(owner_services.OwnerCapCall) -> Result(CapOutcome, satellite.CapDenial) {
  owner_answering(owner_side(config), beyond: fn(_strand, router) { router })
}

/// `owner_capability` over an `OwnerSide` alone, with a place for arms which
/// a `Config` does not carry.
///
/// `beyond` wraps the owner's whole chain for the call's strand, outermost.
/// It is how the peer mailbox joins: `client/serve` composes `peer.*` around
/// the execution's router through `Config.wrap_router`, which the owner has
/// no `Config` to read, so the caller states it again here.
///
/// A call under a seam the owner's surface does not serve is refused, as
/// `execute` refuses an unserved seam on a local host. The executor offers
/// both seams without asking the owner, so this is where an operator's
/// narrower choice is enforced for a remote session.
///
/// ## Examples
///
/// ```gleam
/// // codemode.owner_answering(codemode.owner_side(config), beyond: wrap)
/// ```
///
pub fn owner_answering(
  side: OwnerSide,
  beyond beyond: fn(String, satellite.CapRouter) -> satellite.CapRouter,
) -> fn(owner_services.OwnerCapCall) -> Result(CapOutcome, satellite.CapDenial) {
  fn(call: owner_services.OwnerCapCall) {
    use <- bool.lazy_guard(
      when: !list.contains(surface_seams(side.surface), call.seam),
      return: fn() {
        Error(satellite.CapDenial(
          code: workspace.unsupported_cap_code,
          message: "the session owner does not serve the "
            <> seam_name(call.seam)
            <> " seam",
        ))
      },
    )
    use Nil <- result.try(host_admits(side.host, call))
    let arms = arms_of(side, call.seam)
    let router =
      owner_calls(
        arms,
        emit: refused_emit,
        strand: call.strand,
        source_index: call.source_index,
        over: scheduling(arms.schedules, call, over: owner_mcp(arms)),
      )
      |> beyond(call.strand, _)
      |> with_evolution(side.evolution, call, _)
      |> with_host(side.host, call, _)

    // Dispatch owner request through router.
    case router(owner_request(call)) {
      Ok(satellite.ServedHere(serve)) | Ok(satellite.ScopedService(serve)) ->
        Ok(serve())
      Ok(satellite.ClearedCall(..)) ->
        Error(satellite.CapDenial(
          code: workspace.unsupported_cap_code,
          message: "the session owner has no helper to clear `"
            <> call.cap
            <> "` into",
        ))
      Error(denial) -> Error(denial)
    }
  }
}

// The six evolution operations over `router`, when the owner answers them and
// the call is under the workspace seam, the only seam a local session offers
// them on. Every other call is the router's.
/// Attaches the evolution router to an owner-bound call's chain.
fn with_evolution(
  evolution: Option(fn(owner_services.OwnerCapCall) -> codemode_evolution.Door),
  call: owner_services.OwnerCapCall,
  router: satellite.CapRouter,
) -> satellite.CapRouter {
  case evolution, call.seam {
    Some(build), vet_policy.WorkspaceSeam ->
      codemode_evolution.routing(build(call), over: router)

    Some(_), vet_policy.OrchestrationSeam
    | Some(_), vet_policy.ExtensionSeam
    | Some(_), vet_policy.ResidentSeam
    | None, _
    -> router
  }
}

/// Refuses an owner-bound call the host's seam does not admit. With no host
/// seam every call the surface serves is admitted, as before.
fn host_admits(
  host: Option(OwnerHost),
  call: owner_services.OwnerCapCall,
) -> Result(Nil, satellite.CapDenial) {
  case host {
    None -> Ok(Nil)
    Some(OwnerHost(layer:, ..)) -> host_seam.owner_admits(layer, call.cap)
  }
}

// The host module's calls over `router`, answered from the host's tools under
// a context rebuilt from the call. The tool-list check is the one the host
// handed over, so an owner with no messaging plane asks none, as a local host
// with none would.
/// Attaches the host seam's arm to an owner-bound call's chain.
fn with_host(
  host: Option(OwnerHost),
  call: owner_services.OwnerCapCall,
  router: satellite.CapRouter,
) -> satellite.CapRouter {
  case host {
    None -> router
    Some(OwnerHost(layer:, clock:, holds:)) ->
      host_seam.routing(
        layer,
        holds:,
        ctx: owner_context(call, clock),
        strand: call.strand,
        source_index: call.source_index,
        over: router,
      )
  }
}

/// The context a host tool runs under on an owner that holds no workspace:
/// the call's coordinates and the session's clock, with every part that
/// belongs to a machine empty and refusing. A host's tools act on the host's
/// own state, never on the checkout, which is on the executor.
fn owner_context(call: owner_services.OwnerCapCall, clock: Clock) -> tool.Ctx {
  tool.Ctx(
    workspace: "",
    strand: call.strand,
    op_id: call.op_id,
    step_id: call.step_id,
    source_index: call.source_index,
    base_policy: policy.workspace_default(""),
    directory_access: directory_access.none(),
    grants: [],
    demand: exec.BestEffort,
    env: [],
    clock:,
    filesystem: tool.FileSystem(
      read: fn(path) { Error(tool.FsNotFound(path:)) },
      write: fn(path, _bytes) { Error(tool.FsNotFound(path:)) },
      create_directory_all: fn(path) { Error(tool.FsNotFound(path:)) },
      is_file: fn(_path) { Ok(False) },
      read_link: fn(_path) { Ok(tool.LinkMissing) },
      rename: fn(from, _to) { Error(tool.FsNotFound(path: from)) },
    ),
    blob_root: "",
    clear_call: fn(_spec, _events) { Error(broker.BrokerUnavailable) },
    raise_refusal: tool.no_raise(),
    observe_output: tool.ignore_output(),
  )
}

/// The artifact writer of an owner which holds no blob store for a workspace
/// on another node. `report.emit` is the workspace's, so nothing reaches it.
fn refused_emit(
  _artifact: artifact.Artifact,
) -> Result(String, artifact.EmitRefusal) {
  Error(artifact.StoreFailed(
    reason: "the session owner stores no artifacts for a remote workspace",
  ))
}

/// Returns string name of a tool seam.
fn seam_name(seam: vet_policy.Seam) -> String {
  case seam {
    vet_policy.WorkspaceSeam -> "workspace"
    vet_policy.OrchestrationSeam -> "orchestration"
    vet_policy.ExtensionSeam -> "extension"
    vet_policy.ResidentSeam -> "resident"
  }
}

// The MCP arm over a base which answers nothing: a name no owner arm claims
// is denied instead of being handed to the default router, which would plan
// a jailed process.
/// Composes MCP router for owner capability calls.
fn owner_mcp(arms: OwnerArms) -> satellite.CapRouter {
  mcp_wiring.routing(arms.mcp, over: fn(request: satellite.CapRequest) {
    Error(satellite.CapDenial(
      code: workspace.unsupported_cap_code,
      message: "`" <> request.cap <> "` is not answered by the session owner",
    ))
  })
}

// `schedule.*` over `inner`, and only those three names. The workspace seam
// answers every harness-side capability, so it is fenced by name here: the
// owner serves the scheduling arm of it and none of the filesystem, scratch,
// job or emit arms beside it. The seam is built from the scheduling door
// alone, and the closures for what the owner does not serve refuse.
/// Attaches scheduling router if door is present.
fn scheduling(
  door: Option(scheduleseam.Door),
  call: owner_services.OwnerCapCall,
  over inner: satellite.CapRouter,
) -> satellite.CapRouter {
  let routed = workspace.routing(schedule_seam(door, call.strand), over: inner)
  fn(request: satellite.CapRequest) {
    case
      list.contains(
        [
          workspace.schedule_create_cap,
          workspace.schedule_list_cap,
          workspace.schedule_cancel_cap,
        ],
        request.cap,
      )
    {
      True -> routed(request)
      False -> inner(request)
    }
  }
}

// A workspace seam whose only live closures are the scheduling ones, bound to
// the calling strand as `workspace_seam_with_access` binds them. Everything
// else answers that the owner has no workspace, which `scheduling` never
// reaches because it routes by name.
/// Constructs ScheduleSeam record for execution.
fn schedule_seam(
  door: Option(scheduleseam.Door),
  strand: String,
) -> workspace.Workspace {
  let no_files =
    workspace.ListRefused(tool.FsFailure(
      path: "",
      reason: "the session owner holds no workspace files",
    ))
  workspace.Workspace(
    fs_read: fn(_path) { Error(no_files) },
    fs_list: fn(_path) { Error(no_files) },
    fs_write: fn(_path, _contents) { Error(no_files) },
    fs_edit: fn(_path, _edits) { Error(no_files) },
    kv_get: scratch.none().get,
    kv_set: scratch.none().set,
    kv_delete: scratch.none().delete,
    schedule_create: fn(request) {
      schedule_create_in(door, request, on: strand)
    },
    schedule_list: fn() { schedule_list_in(door, strand) },
    schedule_cancel: fn(name, target) {
      schedule_cancel_in(door, name, target, on: strand)
    },
    jobs: workspace.no_jobs(),
    emit: refused_emit,
    emit_ceiling: artifact.default_emit_ceiling,
  )
}

// The request an owner arm is given. The arms read the capability, its
// arguments and its ordinal; the fields that describe a jailed process are
// inert here, because nothing on this side clears one.
/// Converts an OwnerCall into a satellite CapRequest.
fn owner_request(call: owner_services.OwnerCapCall) -> satellite.CapRequest {
  satellite.CapRequest(
    cap: call.cap,
    args: call.args,
    identity: identity.run_phase(identity.for_execution(
      op_id: call.op_id,
      step_id: call.step_id,
      budget: budget.Budget(max_outstanding: 1, deadline_ms: 0),
    )),
    base_policy: policy.workspace_default("/"),
    demand: exec.BestEffort,
    env: [],
    cwd: "/",
    ordinal: call.ordinal,
  )
}

// The effect router: arms over the shipped table.
//
// Outermost is the harness-side bridge — `fs.read`, `fs.list`, `kv.*`,
// `report.emit` — then read-only search, then the language-server arm
// answering `lsp.*` where the host has a door, then the MCP arm answering
// `mcp.<server>`, then `satellite.default_router`, which clears `proc.run` into a jail and
// refuses everything it does not know. Each arm hands what it does not
// answer to the one beneath, so nothing about `proc.run` or about what
// the default table refuses changes shape.
//
// Only the innermost arm builds a `broker.CallSpec`. The other two
// return `satellite.ServedHere` plans exclusively: a workspace read, a
// process-local store write and a blob mint are requests the harness
// answers itself, entering no jail and composing no policy, for the
// reason `codemode/workspace`'s module doc argues at length — a policy
// whose enforcer is not present is not a check.
//
// The layer, store and blob root are read off the host. Both selections
// on an Agency-backed host share these effects under the same policy.
/// Composes the capability router for the workspace seam.
fn workspace_router(
  config: Config,
  request: codemode_tool.Request,
) -> satellite.CapRouter {
  let access =
    directory_access.approved(request.directory_access, request.grants)
  let arms = owner_arms(config, vetting_seam(request.seam))
  let mcp_router = mcp_wiring.routing(arms.mcp, over: satellite.default_router)

  // Attach LSP router if language server door is available.
  let lsp_router = case lsp_on(config, vetting_seam(request.seam)) {
    None -> mcp_router
    Some(door) ->
      codemode_lsp.routing(
        codemode_rename.seam(
          door,
          workspace: request.workspace,
          roots: access.writable,
          protected: request.base_policy.protected,
        ),
        over: mcp_router,
      )
  }

  // Attach observation router if observation is configured.
  let lsp_router = case observation_on(config, vetting_seam(request.seam)) {
    None -> lsp_router
    Some(door) -> {
      let #(now, _) = clock.read(config.clock)
      let deadline_ms =
        option.unwrap(config.fixed_deadline, now + request.within_ms)
      let session_clock = config.clock
      codemode_observation.routing(
        door,
        observation.Control(deadline_ms:, now: fn() {
          clock.read(session_clock).0
        }),
        over: lsp_router,
      )
    }
  }

  workspace.routing(
    workspace_seam(config, request),
    over: search_router.routing(
      search_seam_with_access(
        request.workspace,
        directory_access.widen(request.base_policy, access),
        config.blob_root,
      ),
      over: lsp_router,
    ),
  )
}

/// The harness-side closures the workspace seam's router calls, bound to
/// one execution's workspace root and this host's stores.
///
/// Public because it is the whole of what the bridge authorizes, and a
/// test that wants to prove a path is contained should be able to hold
/// exactly these six functions still rather than standing up a satellite
/// to reach them.
///
/// **Every filesystem decision here is `tools/fs`'s.** `resolve_real` is
/// the harness's sole path boundary and `read_text_file` is `fs_read`'s
/// own large-file guard and UTF-8 rule; nothing about either is restated.
/// The one operation with no counterpart in the tool set is *listing* a
/// directory, which the `tool.FileSystem` seam has no primitive for — so
/// the enumeration is `simplifile`'s, exactly as `fs.real_filesystem`'s
/// other primitives are, and it happens only on a path `resolve_real` has
/// already resolved and contained.
///
/// ## Examples
///
/// ```gleam
/// // codemode.workspace_seam(config, request).fs_read("src/main.gleam")
/// ```
///
pub fn workspace_seam(
  config: Config,
  request: codemode_tool.Request,
) -> workspace.Workspace {
  workspace_seam_with_access(
    config,
    access: directory_access.approved(request.directory_access, request.grants),
    captured_policy: Some(
      policy.compose(request.base_policy, request.base_policy, request.grants).0,
    ),
    workspace: request.workspace,
    strand: request.strand,
    // The operation a job started from this program clears under, which
    // is what `broker.abort` addresses: aborting the operation that
    // started a job kills it, and aborting a later one does not, because
    // detachment is what the caller asked for.
    operation: request.op_id,
    // The request's own base policy — the same value the launch composes
    // against — so the bridge's read and write boundaries and the jail's
    // roots and masks are fed from one source.
    session_base: request.base_policy,
  )
}

/// The same bridge, built from the three values it actually reads.
///
/// Separate from `workspace_seam` because an extension dispatch has a
/// `tool.Ctx` and no `codemode_tool.Request`, and an extension satellite
/// reaches `fs.*`, `kv.*`, `schedule.*` and `report.emit` through exactly
/// this bridge (`client/extension/dispatch`). A second construction of
/// these closures would be a second answer to what a jailed program may
/// touch on the host, which is the one question this seam exists to
/// answer once.
///
/// ## Examples
///
/// ```gleam
/// // codemode.workspace_seam_for(config, workspace: "/w", strand: "main",
/// //   base_policy: base).fs_read("src/main.gleam")
/// ```
///
pub fn workspace_seam_for(
  config: Config,
  workspace workspace_root: String,
  strand strand: String,
  operation operation: OpId,
  base_policy base_policy: policy.SandboxPolicy,
) -> workspace.Workspace {
  workspace_seam_with_access(
    config,
    directory_access.none(),
    None,
    workspace_root,
    strand,
    operation,
    base_policy,
  )
}

/// Captures explicit filesystem additions for a whole satellite execution.
///
/// ## Examples
///
/// ```gleam
/// // codemode.workspace_seam_with_access(config, access, policy, root, strand, op, base)
/// ```
///
/// `session_base` is the policy a jailed process of this session is built
/// from. Reads are judged against its `readable_roots` widened by `access`,
/// and refused under its `protected` list; writes keep the workspace plus
/// `access.writable`, and the same `protected` list.
pub fn workspace_seam_with_access(
  config: Config,
  access access: directory_access.Access,
  captured_policy captured_policy: Option(policy.SandboxPolicy),
  workspace workspace_root: String,
  strand strand: String,
  operation operation: OpId,
  session_base session_base: policy.SandboxPolicy,
) -> workspace.Workspace {
  let filesystem = fs.real_filesystem()
  let root = workspace_root
  let request_strand = strand

  // The read callback travels with capability workers, not the host config.
  let blob_root = config.blob_root

  // The schedule closures are the owner's. Taking them from the arms keeps
  // one reading of where `schedule.*` is answered, whichever way it is
  // reached: the extension bridge has no seam of its own and asks for the
  // workspace seam's.
  let schedules = owner_arms(config, vet_policy.WorkspaceSeam).schedules
  let writable = access.writable
  let protected = session_base.protected
  let reads =
    fs.exempting_blob_root(
      directory_access.widen(session_base, access),
      blob_root,
    )
  workspace.Workspace(
    fs_read: fn(path) { read_in(filesystem, root, reads, blob_root, path) },
    fs_list: fn(path) { list_in(filesystem, root, reads, path) },
    fs_write: fn(path, contents) {
      write_in(filesystem, root, writable, protected, path, contents)
    },
    fs_edit: fn(path, edits) {
      edit_in(filesystem, root, writable, protected, path, edits)
    },
    kv_get: config.scratch.get,
    kv_set: config.scratch.set,
    kv_delete: config.scratch.delete,
    // The *caller* is bound here, from the request, and never travels
    // over the cap channel: a program cannot name the strand its own
    // authority comes from. A `target` it does name is checked against
    // that caller by the door, which reads the lineage ledger — so a
    // program reaches its own strand and strands it spawned, and
    // nothing else.
    schedule_create: fn(request) {
      schedule_create_in(schedules, request, on: request_strand)
    },
    schedule_list: fn() { schedule_list_in(schedules, request_strand) },
    schedule_cancel: fn(name, target) {
      schedule_cancel_in(schedules, name, target, on: request_strand)
    },
    // Bound to the same strand and to the caller's real operation, and
    // to nothing a program can write: ownership of a job is the strand,
    // and the operation is what an operator's abort addresses.
    jobs: jobs_in(
      config.jobs,
      strand: request_strand,
      operation:,
      captured_policy:,
    ),
    emit: emitting(filesystem, config.blob_root, config.entropy),
    emit_ceiling: artifact.default_emit_ceiling,
  )
}

/// A host with no jobs actor answers every `job.*` call in band rather
/// than leaving the capabilities unrouted. See `Config.jobs` for why this
/// differs from the scheduling posture next to it.
fn jobs_in(
  door: Option(jobseam.Door),
  strand strand: String,
  operation operation: OpId,
  captured_policy captured_policy: Option(policy.SandboxPolicy),
) -> workspace.JobDoor {
  case door {
    None -> workspace.no_jobs()
    Some(door) ->
      jobtools.capability_door_with_policy(
        door,
        strand,
        operation,
        captured_policy,
      )
  }
}

/// The harness-side closures the search router calls, bound to one
/// execution's workspace root and read policy.
///
/// Public for the reason `workspace_seam_for` is: it is the whole of what
/// `cap/search` authorizes, and a test that wants to prove a root is
/// contained should be able to hold exactly these four functions still
/// rather than standing up a satellite to reach them. A read-only search
/// reaches no store, no schedule and no job, so the workspace, the read
/// policy and the blob root are all it is bound to.
///
/// `session_reads` is the session base policy already widened by explicit
/// directory additions (`directory_access.widen`). Its `readable_roots` and
/// `protected` list are the whole of the read boundary, with the blob root
/// taken off the protected list because it is the one protected entry a
/// read may open (ADR-019), and the jail-replaced roots refused as
/// `tools/fs` refuses them.
///
/// **Every path decision here is `tools/fs.resolve_readable`'s**, the same
/// single boundary the `fs.*` arms go through. What each closure adds is
/// which path it resolves, and the three answers differ:
///
/// - `glob` and `grep` resolve the query's `root`, and the engine keeps
///   containment true for everything the walk reaches by never following
///   a symlink and by skipping protected and jail-replaced subtrees.
/// - `read_lines` resolves the whole path exactly as `fs.read` does, so
///   reading *through* a contained link works and an escaping one is
///   refused.
/// - `stat` resolves the path's **parent** and then names the final
///   component beneath it, because the whole point of `stat` is to report
///   a link as a link. Resolving the leaf too would follow it, and a
///   contained link pointing outside the workspace would either be
///   refused (an answer `stat` should be able to give) or, worse, report
///   its target's kind.
///
/// ## Examples
///
/// ```gleam
/// // codemode.search_seam_with_access("/work", policy.workspace_default("/work"), "/work/.blobs")
/// ```
pub fn search_seam_with_access(
  workspace_root: String,
  session_reads: policy.SandboxPolicy,
  blob_root: String,
) -> search_router.Search {
  let filesystem = fs.real_filesystem()
  let root = workspace_root

  // The blob root is the one protected entry a read may open (ADR-019).
  let reads = fs.exempting_blob_root(session_reads, blob_root)
  search_router.Search(
    glob: fn(under, query) { glob_in(filesystem, root, reads, under, query) },
    grep: fn(under, query) { grep_in(filesystem, root, reads, under, query) },
    stat: fn(path) { stat_in(filesystem, root, reads, blob_root, path) },
    read_lines: fn(path, first, last) {
      read_lines_in(filesystem, root, reads, blob_root, path, first, last)
    },
  )
}

// The workspace root as the real filesystem sees it, which is what
// `tools/search` renders every entry's path against.
//
// Resolved rather than taken verbatim because `resolve_real` resolves the
// root too, and comparing a resolved entry against an unresolved root
// would leave every path absolute the moment the workspace itself sat
// behind a symlink — which is what `/tmp` is on macOS.
fn resolved_workspace(
  filesystem: tool.FileSystem,
  root: String,
) -> Result(String, fs.PathError) {
  fs.resolve_real(filesystem:, workspace: root, path: ".")
}

/// `search.glob`: resolve the workspace and the root through the one
/// boundary, then walk. Every bound is checked inside the engine.
fn glob_in(
  filesystem: tool.FileSystem,
  root: String,
  reads: policy.SandboxPolicy,
  under: String,
  query: search.GlobQuery,
) -> Result(search.Listing, search_router.SearchRefusal) {
  use workspace_root <- result.try(
    resolved_workspace(filesystem, root)
    |> result.map_error(search_router.PathRefused),
  )
  use resolved <- result.try(
    fs.resolve_readable(filesystem, root, reads, under)
    |> result.map_error(search_router.PathRefused),
  )
  search.glob(
    workspace: workspace_root,
    root: resolved,
    protected: fs.walk_exclusions(filesystem, reads.protected, resolved),
    query:,
  )
  |> result.map_error(search_router.QueryRefused)
}

/// `search.grep`: the same two resolutions, then the content scan.
fn grep_in(
  filesystem: tool.FileSystem,
  root: String,
  reads: policy.SandboxPolicy,
  under: String,
  query: search.GrepQuery,
) -> Result(search.Found, search_router.SearchRefusal) {
  use workspace_root <- result.try(
    resolved_workspace(filesystem, root)
    |> result.map_error(search_router.PathRefused),
  )
  use resolved <- result.try(
    fs.resolve_readable(filesystem, root, reads, under)
    |> result.map_error(search_router.PathRefused),
  )
  search.grep(
    workspace: workspace_root,
    root: resolved,
    protected: fs.walk_exclusions(filesystem, reads.protected, resolved),
    query:,
  )
  |> result.map_error(search_router.QueryRefused)
}

/// `search.stat`: resolve the parent, name the leaf beneath it, and let
/// the engine `lstat` that. See `search_seam_with_access`'s doc for why the leaf
/// is deliberately not resolved.
///
/// `display` is the leaf's path relative to the resolved workspace root,
/// which is what the engine echoes back into `Entry.path` — so a program
/// can hand the answer straight to `read_lines` or `fs.read`.
fn stat_in(
  filesystem: tool.FileSystem,
  root: String,
  reads: policy.SandboxPolicy,
  blob_root: String,
  path: String,
) -> Result(search.Entry, search_router.SearchRefusal) {
  use path <- result.try(
    fs.resolve_blob_uri(blob_root, path)
    |> result.map_error(search_router.PathRefused),
  )
  use workspace_root <- result.try(
    resolved_workspace(filesystem, root)
    |> result.map_error(search_router.PathRefused),
  )
  use absolute <- result.try(
    resolved_leaf(filesystem, root, reads, path)
    |> result.map_error(search_router.PathRefused),
  )
  search.stat(path: absolute, display: relative_to(workspace_root, absolute))
  |> result.map_error(search_router.QueryRefused)
}

/// `search.read_lines`: resolve the whole path exactly as `read_in` does,
/// then read the window. A contained symlink reads its target and an
/// escaping one is refused before the engine sees it.
fn read_lines_in(
  filesystem: tool.FileSystem,
  root: String,
  reads: policy.SandboxPolicy,
  blob_root: String,
  path: String,
  first: Int,
  last: Int,
) -> Result(search.Lines, search_router.SearchRefusal) {
  use path <- result.try(
    fs.resolve_blob_uri(blob_root, path)
    |> result.map_error(search_router.PathRefused),
  )
  use resolved <- result.try(
    fs.resolve_readable(filesystem, root, reads, path)
    |> result.map_error(search_router.PathRefused),
  )
  search.read_lines(path: resolved, from: first, to: last)
  |> result.map_error(search_router.QueryRefused)
}

// Where a path's final component sits, once the trailing slash is gone.
type Leaf {
  // The path names no component that could be a symlink of its own —
  // it is `.`, `..`, or a bare root — so resolving the whole of it
  // follows nothing that `stat` was asked about.
  NoLeaf

  // The final component, and the directory it sits in.
  Leaf(parent: String, name: String)
}

/// Returns the final path component after removing a trailing separator.
fn leaf_of(path: String) -> Leaf {
  // Remove only a trailing separator, preserving the filesystem root itself.
  let trimmed = case path != "/" && string.ends_with(path, "/") {
    True -> string.drop_end(path, 1)
    False -> path
  }

  // The final nonempty component is the leaf; a missing component remains absent.
  case list.reverse(string.split(trimmed, "/")) {
    [] -> NoLeaf

    ["", ..] -> NoLeaf

    [".", ..] -> NoLeaf

    ["..", ..] -> NoLeaf

    [name, ..above] -> Leaf(parent: parent_of(list.reverse(above)), name:)
  }
}

/// The directory a leaf sits in, as a path `resolve_real` will accept: no
/// segments at all is this directory, and one empty segment is the
/// filesystem root rather than the empty path `resolve_real` refuses.
fn parent_of(segments: List(String)) -> String {
  case segments {
    [] -> "."

    [""] -> "/"

    named -> string.join(named, "/")
  }
}

/// The absolute path of a leaf whose parent has been resolved.
fn resolved_leaf(
  filesystem: tool.FileSystem,
  root: String,
  reads: policy.SandboxPolicy,
  path: String,
) -> Result(String, fs.PathError) {
  // A missing leaf and a present leaf require different canonical-path treatment.
  case leaf_of(path) {
    NoLeaf -> fs.resolve_readable(filesystem, root, reads, path)

    Leaf(parent:, name:) -> {
      use directory <- result.try(fs.resolve_readable(
        filesystem,
        root,
        reads,
        parent,
      ))

      // The leaf is not resolved, so the protected list is asked about it
      // here: `stat` of a masked file would otherwise report its size.
      fs.refuse_protected_read_in(
        filesystem,
        reads,
        path,
        directory <> "/" <> name,
      )
    }
  }
}

/// How an absolute path under the resolved workspace root is rendered
/// back to a program. The fallback is the absolute path itself, which is
/// unreachable while `resolve_real` is the only way to obtain one of
/// these — containment is exactly the claim that it lies under the root.
fn relative_to(workspace_root: String, absolute: String) -> String {
  use <- bool.guard(when: absolute == workspace_root, return: ".")

  // Only descendants of the workspace root can become workspace-relative paths.
  case string.starts_with(absolute, workspace_root <> "/") {
    True -> string.drop_start(absolute, string.length(workspace_root) + 1)
    False -> absolute
  }
}

// --- schedule.* ------------------------------------------------------------
//
// The bridge between two refusal vocabularies that say the same things.
// `codemode` may not depend on `client`, so `workspace.ScheduleRefusal`
// restates `tools/schedule.Refusal` in its own terms and these three
// functions map across. The mapping is total on both sides by
// construction: every arm below names one constructor, so a new refusal
// on either side fails to compile here rather than silently becoming
// something else.
//
// A shut door answers `ScheduleUnavailable` rather than being routed at
// all — see `Config.schedules`. It cannot be reached in practice, because
// a `None` door leaves the capabilities unrouted; the arm exists so the
// closure is total without a panic.

/// Creates a schedule using only the timing and wake policy exposed by the seam.
fn schedule_create_in(
  door: Option(scheduleseam.Door),
  request: workspace.ScheduleRequest,
  on strand: String,
) -> Result(workspace.ScheduleCreated, workspace.ScheduleRefusal) {
  use door <- with_door(door)
  use timing <- result.try(schedule_timing(request))
  door.create(
    strand,
    schedule_tool.Request(
      name: request.name,
      target: request.target,
      timing:,
      max_fires: request.max_fires,
      expires_after_s: request.expires_after_s,
      wake: requested_wake(request.wake),
      body: request.body,
    ),
  )
  |> result.map(fn(created: schedule_tool.Created) {
    workspace.ScheduleCreated(
      name: created.name,
      target: created.target,
      when: created.when,
      cadence: schedule_cadence(created.cadence),
      wake: granted_wake(created.wake),
    )
  })
  |> result.map_error(schedule_refusal)
}

// `codemode` may not depend on `tools` either, so a wake crossing this
// seam is translated the same way a refusal is. The two directions get a
// function each because different sides read them: `requested_wake`
// carries what the program asked into the door's vocabulary, and
// `granted_wake` carries what the host granted back out.
fn requested_wake(wake: workspace.ScheduleWake) -> schedule_tool.Wake {
  case wake {
    workspace.WakesIdle -> schedule_tool.WakesIdle
    workspace.SteersOnly -> schedule_tool.SteersOnly
  }
}

fn granted_wake(wake: schedule_tool.Wake) -> workspace.ScheduleWake {
  case wake {
    schedule_tool.WakesIdle -> workspace.WakesIdle
    schedule_tool.SteersOnly -> workspace.SteersOnly
  }
}

/// Decodes the requested schedule timing into its typed cadence.
fn schedule_timing(
  request: workspace.ScheduleRequest,
) -> Result(schedule_tool.RequestedTiming, workspace.ScheduleRefusal) {
  let named =
    [
      option.map(request.in_seconds, schedule_tool.In),
      option.map(request.every_seconds, schedule_tool.Every),
      option.map(request.cron, fn(expression) {
        schedule_tool.Cron(expression:, utc_offset: request.utc_offset)
      }),
      option.map(request.at, schedule_tool.At),
    ]
    |> option.values

  // The named timing shape selects which validated cadence is constructed.
  case named {
    [only] -> Ok(only)

    // The router has already refused none and more than one, so both of
    // these are unreachable in practice; the arm exists so this closure
    // is total without a panic, and says so in the one vocabulary the
    // caller can read.
    [] | [_first, _second, ..] ->
      Error(workspace.ScheduleInvalid(
        reason: "give exactly one of in_seconds, every_seconds, cron or at",
      ))
  }
}

/// Lists schedules owned by the current seam identity.
fn schedule_list_in(
  door: Option(scheduleseam.Door),
  strand: String,
) -> Result(List(workspace.ScheduleRow), workspace.ScheduleRefusal) {
  use door <- with_door(door)
  door.list(strand)
  |> result.map(fn(rows) {
    list.map(rows, fn(row: schedule_tool.Listed) {
      workspace.ScheduleRow(
        name: row.name,
        target: row.target,
        when: row.when,
        cadence: schedule_cadence(row.cadence),
        wake: granted_wake(row.wake),
        fired: row.fired,
        body: row.body,
      )
    })
  })
  |> result.map_error(schedule_refusal)
}

/// Cancels a schedule only through the seam’s authorized scheduler door.
fn schedule_cancel_in(
  door: Option(scheduleseam.Door),
  name: String,
  target: Option(String),
  on strand: String,
) -> Result(Nil, workspace.ScheduleRefusal) {
  use door <- with_door(door)
  door.cancel(strand, name, target) |> result.map_error(schedule_refusal)
}

/// Runs the request through the configured scheduler door and maps its refusal.
fn with_door(
  door: Option(scheduleseam.Door),
  then: fn(scheduleseam.Door) -> Result(a, workspace.ScheduleRefusal),
) -> Result(a, workspace.ScheduleRefusal) {
  case door {
    None ->
      Error(workspace.ScheduleUnavailable(
        reason: "this session serves no scheduling plane",
      ))
    Some(door) -> then(door)
  }
}

/// Maps a scheduler refusal into the code-mode result vocabulary.
fn schedule_refusal(
  refusal: schedule_tool.Refusal,
) -> workspace.ScheduleRefusal {
  case refusal {
    schedule_tool.Invalid(reason:) -> workspace.ScheduleInvalid(reason:)
    schedule_tool.CeilingReached(..) ->
      workspace.ScheduleLimitReached(reason: schedule_tool.refusal_reason(
        refusal,
      ))
    schedule_tool.NameTaken(..) ->
      workspace.ScheduleNameTaken(reason: schedule_tool.refusal_reason(refusal))
    schedule_tool.NotFound(..) ->
      workspace.ScheduleNotFound(reason: schedule_tool.refusal_reason(refusal))
    schedule_tool.Unavailable(reason:) -> workspace.ScheduleUnavailable(reason:)
  }
}

/// `fs.read`: resolve, then read, with both refusals kept structured.
/// This is the whole of it — every decision belongs to one of the two
/// `tools/fs` functions called here, and the bridge's contribution is to
/// name the seam the failure came from.
fn read_in(
  filesystem: tool.FileSystem,
  root: String,
  reads: policy.SandboxPolicy,
  blob_root: String,
  path: String,
) -> Result(String, workspace.FsRefusal) {
  use path <- result.try(
    fs.resolve_blob_uri(blob_root, path)
    |> result.map_error(workspace.ReadPathRefused),
  )
  use resolved <- result.try(
    fs.resolve_readable(filesystem, root, reads, path)
    |> result.map_error(workspace.ReadPathRefused),
  )
  fs.read_text_file(filesystem:, resolved:)
  |> result.map_error(workspace.ReadRefused)
}

/// `fs.write`: resolve through `resolve_writable` — containment plus the
/// protected-path refusal, the same one function the model's own
/// `fs_write` calls (#105) — then write whole through the seam. Both
/// decisions are `tools/fs`'s; the bridge's contribution is the seam name
/// on the refusal.
///
/// The write itself is `fs.write_whole`, which is what `fs_write` calls
/// too, so **both doors create missing parent directories**. The
/// alternative was a bridge where `fs.write("new_dir/file.txt", ..)`
/// failed with an errno while the model's own tool, given the same path,
/// succeeded — one workspace behaving two ways depending on which door a
/// write came through, and the difference discoverable only by hitting
/// it. `fs_write`'s description promises parents are created; a program
/// reading `cap/fs.write`'s "creating or replacing the whole file" has
/// every reason to expect the same file to appear.
fn write_in(
  filesystem: tool.FileSystem,
  root: String,
  roots: List(String),
  protected: List(String),
  path: String,
  contents: String,
) -> Result(Nil, workspace.FsRefusal) {
  use resolved <- result.try(
    fs.resolve_writable_roots(filesystem, root, roots, protected, path)
    |> result.map_error(workspace.PathRefused),
  )
  fs.write_whole(filesystem:, resolved:, bytes: <<contents:utf8>>)
  |> result.map_error(workspace.WriteRefused)
}

/// `fs.edit`: read-apply-write inside this one closure, which is the
/// tightest window the seam can offer (the module doc of
/// `codemode/workspace` carries the ruling). The read reuses
/// `read_text_file`, so an edit of a too-large or non-text file is
/// refused with the same guards a read is; the apply is
/// `workspace.apply_replacements`, pure and corpus-pinned; the write goes
/// through the same resolved, protected-checked path the read used.
fn edit_in(
  filesystem: tool.FileSystem,
  root: String,
  roots: List(String),
  protected: List(String),
  path: String,
  edits: List(workspace.Replacement),
) -> Result(Nil, workspace.FsRefusal) {
  use resolved <- result.try(
    fs.resolve_writable_roots(filesystem, root, roots, protected, path)
    |> result.map_error(workspace.PathRefused),
  )
  use text <- result.try(
    fs.read_text_file(filesystem:, resolved:)
    |> result.map_error(workspace.ReadRefused),
  )
  use edited <- result.try(
    workspace.apply_replacements(text, edits)
    |> result.map_error(workspace.EditRefused),
  )
  filesystem.write(resolved, <<edited:utf8>>)
  |> result.map_error(workspace.WriteRefused)
}

/// `fs.list`: resolve through the same boundary, then enumerate.
///
/// Two properties are worth stating because neither is obvious.
///
/// The listing is bounded *before* it is built: `simplifile.read_directory`
/// hands back every name, and the count is checked against
/// `workspace.max_list_entries` before a single entry is classified, so a
/// directory with a hundred thousand files costs one readdir rather than a
/// hundred thousand `read_link` calls followed by a refusal.
///
/// `is_directory` is answered with lstat semantics, through the seam's own
/// `read_link`: a symlink is reported as **not** a directory whatever it
/// points at. That is the safe direction — the answer says nothing about a
/// target that may lie outside the workspace — and the honest one, since
/// `fs.read` through that link would be refused by `resolve_real` anyway.
fn list_in(
  filesystem: tool.FileSystem,
  root: String,
  reads: policy.SandboxPolicy,
  path: String,
) -> Result(List(workspace.DirEntry), workspace.FsRefusal) {
  use resolved <- result.try(
    fs.resolve_readable(filesystem, root, reads, path)
    |> result.map_error(workspace.ReadPathRefused),
  )
  use names <- result.try(
    simplifile.read_directory(resolved)
    |> result.map_error(listing_refusal(resolved, _)),
  )
  use bounded <- result.try(within_listing_bound(names))
  Ok(list.map(bounded, fn(name) { classify(filesystem, resolved, name) }))
}

/// Why a listing did not happen. `ENOTDIR` is pulled out of the errno
/// crowd because it is the one a program can act on: it means the path is
/// there and `fs.read` is the call that was wanted, which is a repair,
/// where "filesystem error on /work/x: enotdir" is a puzzle. Everything
/// else keeps the backend's own description, since inventing a sentence
/// for an errno nobody anticipated is how a refusal starts lying.
///
/// `simplifile.read_directory` is what classifies here rather than a
/// prior stat, which also settles the special files: a FIFO, a socket or
/// a device node is not a directory and `readdir` says so with the same
/// `Enotdir`, so all of them reach a program under the honest name
/// without this needing a file-type vocabulary the `tool.FileSystem`
/// seam does not have.
fn listing_refusal(
  resolved: String,
  error: simplifile.FileError,
) -> workspace.FsRefusal {
  case error {
    simplifile.Enotdir -> workspace.NotADirectory(path: resolved)
    _other ->
      workspace.ListRefused(tool.FsFailure(
        path: resolved,
        reason: simplifile.describe_error(error),
      ))
  }
}

/// The count check, kept as its own function so the O(n) walk it needs is
/// visible: `list.length` over a directory listing is a walk of exactly
/// the thing being bounded, which is the one shape where it is the right
/// answer rather than lint R5's.
fn within_listing_bound(
  names: List(String),
) -> Result(List(String), workspace.FsRefusal) {
  let count = list.length(names)

  // Listings over the configured entry ceiling are refused before materialization.
  case count > workspace.max_list_entries {
    True ->
      Error(workspace.TooManyEntries(count:, limit: workspace.max_list_entries))
    False -> Ok(names)
  }
}

/// Classifies a filesystem child using its link target without escaping the root.
fn classify(
  filesystem: tool.FileSystem,
  directory: String,
  name: String,
) -> workspace.DirEntry {
  let child = directory <> "/" <> name

  // A symlink remains a distinct filesystem entry and is not mistaken for its target.
  let is_directory = case filesystem.read_link(child) {
    // A symlink, a path that vanished between the readdir and this call,
    // or a seam that would not answer: none of them is a directory this
    // listing should send a program into.
    Ok(tool.LinkTarget(..)) | Ok(tool.LinkMissing) | Error(_) -> False

    // "Not a regular file" stands in for "directory", which over-reports
    // on the special files: a FIFO, a socket or a device node in the
    // workspace is reported here as a directory. `tool.LinkStatus`
    // cannot separate them — it answers link / not-a-link / missing —
    // and the seam has no `is_directory`, so the honest answer is not
    // reachable from what this function is handed. The consequence is
    // bounded: a program that follows the listing into one gets
    // `NotADirectory` from `fs.list` naming the path. An `fs.read` of a
    // FIFO is worse than a refusal — `file:read_file` on a reader-less
    // pipe blocks, so the call hangs against its own timeout rather
    // than answering `WrongKind`. Widening the seam is the fix if this
    // ever costs anything real.
    Ok(tool.NotALink) -> filesystem.is_file(child) == Ok(False)
  }

  workspace.DirEntry(name:, is_directory:)
}

/// `report.emit`: the same content-addressed write `tools/blob` performs
/// for an overflowed tool output, into the same store, through the same
/// `blob.write_addressed`.
///
/// Idempotent by construction, which is why nothing here checks for a
/// prior emission: the id *is* the SHA-256 of the bytes, so emitting the
/// same artifact twice answers the same id and writes the file once. The
/// `is_file` probe before the write is not a correctness guard — it saves
/// rewriting bytes that are already there, exactly as `blob.bound` does.
///
/// The write is staged and renamed rather than performed in place. An
/// address that vouches for content is only worth anything if nothing can
/// ever be reached under it but that content, and a direct write leaves
/// exactly that: a torn file whose SHA-256 name says it is whole, which
/// every later reader believes. `blob.write_addressed`'s doc carries the
/// argument; what this side owes it is a staging name unique to one
/// write, since two concurrent first emissions of identical bytes are
/// precisely what a content address cannot tell apart. Eight bytes off
/// the session's own entropy is that, and the `.tmp` it leaves behind on
/// a crash is garbage rather than a lie.
fn emitting(
  filesystem: tool.FileSystem,
  blob_root: String,
  entropy: fn(Int) -> BitArray,
) -> artifact.Emit {
  fn(art: artifact.Artifact) {
    let ref = blob.ref_for(art.bytes)
    let path = blob.ref_path(blob_root, ref)
    use Nil <- result.try(
      filesystem.create_directory_all(blob_root)
      |> result.map_error(store_failed),
    )
    use present <- result.try(
      filesystem.is_file(path) |> result.map_error(store_failed),
    )

    // An absent report destination skips emission; a present one is sent to the emitter.
    use Nil <- result.try(case present {
      True -> Ok(Nil)
      False ->
        blob.write_addressed(
          filesystem:,
          path:,
          temporary: blob.temp_path(blob_root, ref, staging_tag(entropy)),
          bytes: art.bytes,
        )
        |> result.map_error(store_failed)
    })

    Ok(ref)
  }
}

// What makes one emission's staging file its own. Random rather than
// derived, because nothing in an `artifact.Artifact` distinguishes two
// concurrent emissions of the same bytes — that is what a content
// address means — and the emit closure is built once per execution, so
// there is no per-call coordinate to reach for either.
const staging_tag_bytes = 8

fn staging_tag(entropy: fn(Int) -> BitArray) -> String {
  entropy(staging_tag_bytes) |> bit_array.base16_encode |> string.lowercase
}

/// Explains why a code-mode result could not be stored.
fn store_failed(error: tool.FsError) -> artifact.EmitRefusal {
  artifact.StoreFailed(reason: case error {
    tool.FsNotFound(path:) -> "the blob store is missing: " <> path
    tool.FsPermissionDenied(path:) -> "the blob store is not writable: " <> path
    tool.FsFailure(path:, reason:) ->
      "the blob store would not take the artifact (" <> path <> "): " <> reason
  })
}

/// The lifetime admission ceilings the execution runs under.
///
/// The effect and Agency routers overlap in exactly one capability.
/// The test a capability has to meet is `satellite.CapCeiling`'s: does a
/// call *mint something that outlives the execution*. On the orchestration
/// seam four of the six `strand.*` calls do — a child strand, a durable
/// message that can start a run, a durable register, and the scan that
/// reads them. On the workspace seam none of `fs.read`, `fs.list` or
/// `kv.*` does: two are reads bounded by their own size guards, and the
/// scratch store is bounded store-side by a byte cap with eviction, which
/// is the right instrument for something that must not *grow* rather than
/// something that must not be called often.
///
/// `fs.write` and `fs.edit` are the arms that argument has to be made
/// about rather than around, because they are writes and what they write
/// outlives the execution. They have no ceiling because the numbers
/// already bound them and a ceiling would not. One bridged write is
/// capped by the 16 MiB cap-channel frame — far under the 1 GiB
/// `limits.fsize_bytes` the same execution's jailed `proc.run` writes
/// under, so the bridge is the *narrower* door onto the same workspace —
/// and the loop is bounded by the wall deadline and the pooled
/// outstanding-effect cap, exactly as a jailed write loop is. What
/// separates them from `report.emit` is the kind of thing written: a
/// workspace file is the program's working state, overwritten by the
/// next write to the same path, inside a tree the operator already made
/// writable; an artifact is a mint into a store the session curates,
/// which nothing replaces. `codemode/workspace.ceilings` carries the
/// whole of it.
///
/// `report.emit` is the one shared limit: every admitted call writes
/// a content-addressed file into a store that outlives the session. So the
/// workspace seam's ceiling list is not empty — it was, and this comment
/// said so, until `report.emit` routed.
///
/// Read off the surface beside the router. An Agency-backed host gets both
/// ceiling lists with one `report.emit` entry. Only the spawn number is a
/// surface setting; the rest are the routers' constants.
fn surface_ceilings(
  config: Config,
  request: codemode_tool.Request,
) -> List(satellite.CapCeiling) {
  let workspace_ceilings = workspace.ceilings(workspace_seam(config, request))

  // The configured surface selects the compile, run and output ceilings.
  let ceilings = case config.surface {
    Workspace -> workspace_ceilings
    Orchestration(spawn_ceiling:, ..) | Both(spawn_ceiling:, ..) ->
      list.append(
        workspace_ceilings,
        orchestration.ceilings(
          spawn_ceiling,
          emit_admissions: artifact.default_emit_ceiling,
        )
          |> list.filter(fn(ceiling) { ceiling.cap != artifact.emit_cap }),
      )
  }

  // Notes ceilings apply only when that service is present on the request seam.
  let ceilings = case notes_on(config, vetting_seam(request.seam)) {
    None -> ceilings
    Some(_) -> list.append(ceilings, notes.ceilings())
  }

  // Attention ceilings apply only when its closures are wired on this seam.
  let ceilings = case attention_on(config, vetting_seam(request.seam)) {
    None -> ceilings
    Some(_) -> list.append(ceilings, codemode_attention.ceilings())
  }

  // Each inference is billed, so its quota comes with its door.
  let ceilings = case infer_for(config.infer, vetting_seam(request.seam)) {
    None -> ceilings
    Some(_) -> list.append(ceilings, infer.ceilings())
  }

  // Add evolution and observation ceilings when enabled.

  // Evolution ceilings apply only when evolution is configured on this seam.
  let ceilings = case evolution_on(config, vetting_seam(request.seam)) {
    None -> ceilings
    Some(_) -> list.append(ceilings, codemode_evolution.ceilings())
  }

  // Observation ceilings apply only when snapshot observation is available.
  case observation_on(config, vetting_seam(request.seam)) {
    None -> ceilings
    Some(_) -> list.append(ceilings, codemode_observation.ceilings())
  }
}

/// The hermetic build's configuration. It carries no operation, step or
/// budget of its own any more: those arrive with the `PhaseIdentity` the
/// pipeline derives, which is what stops a second set of coordinates from
/// being written here.
///
/// ## Examples
///
/// ```gleam
/// // codemode.build_config(config, request).timeout_ms
/// //   == config.build_timeout_ms
/// ```
///
pub fn build_config(
  config: Config,
  request: codemode_tool.Request,
) -> build.BuildConfig {
  build.BuildConfig(
    broker: config.broker,
    seed_root: config.seed_root,
    gleam_path: config.gleam_path,
    base_policy: execution_policy(request.base_policy),
    // The Gleam and Erlang toolchains live outside the workspace; the
    // build root is the only thing it may write. The roots are the
    // session base's own rather than `["/"]`, because under
    // `protocol-change/020` the base names the regions a build may read
    // and a requirement naming a wider one would be refused by the meet
    // instead of reaching anything.
    toolchain_roots: request.base_policy.readable_roots,
    demand: request.demand,
    env: [#("PATH", config.toolchain_path)],
    dependencies: compile.default_dependencies(),
    timeout_ms: config.build_timeout_ms,
    observe: request.observe_output,
  )
}

/// The one pooled budget the whole execution draws on: the build, the
/// node, and every capability call the program makes.
///
/// ## Examples
///
/// ```gleam
/// // codemode.pooled_budget(config, 9000).deadline_ms == 9000
/// ```
///
pub fn pooled_budget(config: Config, deadline_ms: Int) -> Budget {
  budget.Budget(
    max_outstanding: config.max_outstanding,
    deadline_ms: deadline_ms,
  )
}

/// The base policy a code-mode execution is judged against: the session's
/// own, plus the two cap-channel environment names and nothing else.
///
/// See the module doc for why the addition is necessary and what it does
/// not widen. Every other dimension — writable roots, readable roots,
/// protected paths, the network posture, the limits, the scratch — is the
/// session's, unchanged, and each jailed stage then narrows it further.
///
/// ## Examples
///
/// ```gleam
/// // codemode.execution_policy(base).writable_roots == base.writable_roots
/// ```
///
pub fn execution_policy(base: SandboxPolicy) -> SandboxPolicy {
  policy.SandboxPolicy(
    ..base,
    env_allow: list.unique(
      list.append(base.env_allow, [launch.sock_env, launch.token_env]),
    ),
  )
}

// --- translating the pipeline's vocabulary --------------------------------

/// One pipeline outcome in the vocabulary the tool speaks.
///
/// The narrowing is deliberate on one axis only: `satellite.RunError`'s
/// eight variants collapse to the four that read differently to a model —
/// you ran out of time, your program died, it never started, the channel
/// broke — with the pipeline's own reason text carried through verbatim so
/// nothing diagnostic is lost.
///
/// ## Examples
///
/// ```gleam
/// // codemode.translate(pipeline.RunFailed(satellite.DeadlineExceeded))
/// //   == codemode_tool.RunFailed(codemode_tool.DeadlineExceeded)
/// ```
///
pub fn translate(outcome: pipeline.ExecOutcome) -> codemode_tool.ExecResult {
  case outcome {
    pipeline.VetRejected(rejections:) ->
      codemode_tool.VetRejected(list.map(rejections, rejection))
    pipeline.CompileFailed(error:) ->
      codemode_tool.CompileFailed(compile_failure(error))
    pipeline.RunFailed(error:) -> codemode_tool.RunFailed(run_failure(error))
    pipeline.Ran(source: _, artifact:, outcome:) ->
      codemode_tool.Ran(
        outcome: program_outcome(outcome),
        manifest_hash: artifact.manifest_hash,
      )
  }
}

/// Builds the result for execution rejected before the command ran.
fn rejection(rejection: vet.Rejection) -> codemode_tool.Rejection {
  codemode_tool.Rejection(
    rule: case rejection.rule {
      vet.NoForeignInterface -> codemode_tool.NoForeignInterface
      vet.ImportNotAllowed -> codemode_tool.ImportNotAllowed
      vet.Unparseable -> codemode_tool.Unparseable
    },
    detail: rejection.detail,
    location: case rejection.location {
      vet.SourceSpan(start:, end:) -> codemode_tool.SourceSpan(start:, end:)
      vet.SourcePoint(byte_offset:) -> codemode_tool.SourcePoint(byte_offset:)
      vet.Unlocated -> codemode_tool.Unlocated
    },
  )
}

/// Builds a result that distinguishes compilation failure from runtime failure.
fn compile_failure(
  error: compile.CompileError,
) -> codemode_tool.CompileFailure {
  case error {
    compile.WorkspaceSetupFailed(reason:) ->
      codemode_tool.WorkspaceSetupFailed(reason:)
    compile.BuildRejected(diagnostics:) ->
      codemode_tool.BuildRejected(diagnostics:)
    compile.BuildUnavailable(reason:) -> codemode_tool.BuildUnavailable(reason:)
    compile.ArtifactIncomplete(reason:) ->
      codemode_tool.ArtifactIncomplete(reason:)
  }
}

/// Builds the result for a program that compiled but failed during execution.
fn run_failure(error: satellite.RunError) -> codemode_tool.RunFailure {
  case error {
    satellite.DeadlineExceeded -> codemode_tool.DeadlineExceeded
    satellite.SatelliteGone(reason:) -> codemode_tool.SatelliteGone(reason:)
    satellite.ChannelFaulted(reason:) -> codemode_tool.ChannelFaulted(reason:)
    satellite.OutcomeMalformed(reason:) ->
      codemode_tool.ChannelFaulted(
        reason: "malformed outcome frame: " <> reason,
      )
    satellite.TokenMintFailed(reason:) ->
      codemode_tool.StartFailed(
        reason: "the cap token would not mint: " <> reason,
      )
    satellite.TokenFileFailed(reason:) ->
      codemode_tool.StartFailed(
        reason: "the cap token file could not be written: " <> reason,
      )
    satellite.HostUnavailable(reason:) ->
      codemode_tool.StartFailed(reason: "the cap-channel host: " <> reason)
    satellite.LaunchRejected(reason:) -> codemode_tool.StartFailed(reason:)
  }
}

/// Converts the satellite program outcome into the code-mode result.
fn program_outcome(outcome: satellite.Outcome) -> codemode_tool.Outcome {
  case outcome {
    satellite.Completed(value:) -> codemode_tool.Completed(value:)
    satellite.Errored(message:, details:) ->
      codemode_tool.Errored(message:, details:)
  }
}

// --- what actually ran -----------------------------------------------------

/// Restates the pipeline's enforcement reports in the tool's own vocabulary
/// (`tools` cannot see `codemode`, so the two shapes are mirrors, as
/// `Outcome` already is).
///
/// The applied layers and the skipped ones are separated here rather than
/// left as one list with `skip:` prefixes in it, so no renderer downstream
/// can present a layer the kernel did not provide as one it did.
fn translate_enforcement(
  reports: enforcement.Enforcement,
) -> codemode_tool.Enforcement {
  codemode_tool.Enforcement(
    build: stage_report(reports.build),
    node: stage_report(reports.node),
  )
}

/// Stages a report only when its destination is available and permitted.
fn stage_report(report: enforcement.Report) -> codemode_tool.Report {
  // The report variant determines whether a successful result can be staged.
  case report {
    enforcement.Unreported(reason:) -> codemode_tool.Unreported(reason:)
    enforcement.Reported(entries: _, degraded:) -> {
      let #(applied, skipped) = enforcement.layers(report)
      codemode_tool.Enforced(applied:, skipped:, degraded:)
    }
  }
}

// Neither stage ran, and the result says so for both rather than leaving
// a silence for a reader to fill in.
fn nothing_dispatched(reason: String) -> codemode_tool.Enforcement {
  codemode_tool.Enforcement(
    build: codemode_tool.Unreported(reason:),
    node: codemode_tool.Unreported(reason:),
  )
}

/// Resolves the directory that owns an absolute path.
fn directory_of(path: String) -> String {
  case string.split(path, "/") {
    [_file] -> "."
    parts ->
      case list.reverse(parts) {
        [_file, ..rest] ->
          case string.join(list.reverse(rest), "/") {
            "" -> "/"
            directory -> directory
          }
        [] -> "."
      }
  }
}

// The host seam a seam selection sees. Installed extensions and resident
// hooks keep the allowlists they were installed and frozen under, so a host
// seam narrows code-mode programs alone.
/// Returns the host seam authorized for the current seam.
fn host_on(config: Config, seam: vet_policy.Seam) -> Option(host_seam.Layer) {
  case seam {
    vet_policy.WorkspaceSeam | vet_policy.OrchestrationSeam -> config.host
    vet_policy.ExtensionSeam | vet_policy.ResidentSeam -> None
  }
}

// The language-server door a seam sees. Installed extensions and resident
// hooks never see it, for `seam_mcp`'s reasons: an extension's allowlist
// is fixed and recorded at install, and a resident body has no capability
// channel at all. This one choice gates the import, the rendered surface,
// the advertised calls and the router arm together.
/// Returns the language-server door authorized for the current seam.
fn lsp_on(config: Config, seam: vet_policy.Seam) -> Option(query.Door) {
  case seam {
    vet_policy.WorkspaceSeam | vet_policy.OrchestrationSeam -> config.lsp
    vet_policy.ExtensionSeam | vet_policy.ResidentSeam -> None
  }
}

/// The evolution plane is the workspace seam's alone. `propose` names a
/// workspace directory and every operation is bound to a workspace execution,
/// and an orchestration program reaches the plane by spawning one that does.
/// Extensions and resident hooks never see it. This one choice gates the
/// import, the advertised calls, the quotas and the router arm together.
fn evolution_on(
  config: Config,
  seam: vet_policy.Seam,
) -> Option(fn(tool.Ctx) -> codemode_evolution.Door) {
  case seam {
    vet_policy.WorkspaceSeam -> config.evolution
    vet_policy.OrchestrationSeam
    | vet_policy.ExtensionSeam
    | vet_policy.ResidentSeam -> None
  }
}

// Installed extensions and resident hooks do not inherit model note writes.
// This choice gates the import surface, advertised calls, router, and quotas.
fn notes_on(config: Config, seam: vet_policy.Seam) -> Option(notes.Door) {
  notes_for(config.notes, seam)
}

// The attention door follows the notes door's seams: programs of the workspace
// and orchestration seams may record a question or a find, and installed
// extensions and resident hooks may not.
fn attention_on(
  config: Config,
  seam: vet_policy.Seam,
) -> Option(codemode_attention.Door) {
  attention_for(config.attention, seam)
}

/// Returns the attention service authorized for the seam.
fn attention_for(
  door: Option(codemode_attention.Door),
  seam: vet_policy.Seam,
) -> Option(codemode_attention.Door) {
  case seam {
    vet_policy.WorkspaceSeam | vet_policy.OrchestrationSeam -> door
    vet_policy.ExtensionSeam | vet_policy.ResidentSeam -> None
  }
}

/// Returns the model a program of this seam may ask. An installed extension and
/// a resident hook run without anybody choosing to spend, so neither gets it.
fn infer_for(
  door: Option(infer.Door),
  seam: vet_policy.Seam,
) -> Option(infer.Door) {
  case seam {
    vet_policy.WorkspaceSeam | vet_policy.OrchestrationSeam -> door
    vet_policy.ExtensionSeam | vet_policy.ResidentSeam -> None
  }
}

/// Returns the note service authorized for the current seam.
fn notes_for(
  door: Option(notes.Door),
  seam: vet_policy.Seam,
) -> Option(notes.Door) {
  case seam {
    vet_policy.WorkspaceSeam | vet_policy.OrchestrationSeam -> door
    vet_policy.ExtensionSeam | vet_policy.ResidentSeam -> None
  }
}

/// The bridge keeps the resolved timing typed until the workspace wire encoder.
/// It never reconstructs cadence by reading the human-facing `when` string.
fn schedule_cadence(
  cadence: schedule_tool.Cadence,
) -> workspace.ScheduleCadence {
  case cadence {
    schedule_tool.IntervalCadence(seconds:, expiry:) ->
      workspace.Interval(seconds:, expiry: schedule_expiry(expiry))
    schedule_tool.CronCadence(expression:, utc_offset_s:, expiry:) ->
      workspace.Cron(
        expression:,
        utc_offset_s:,
        expiry: schedule_expiry(expiry),
      )
    schedule_tool.OneShotCadence(at_unix_s:) -> workspace.OneShot(at_unix_s:)
  }
}

fn schedule_expiry(expiry: schedule_tool.Expiry) -> workspace.ScheduleExpiry {
  workspace.ScheduleExpiry(
    max_fires: expiry.max_fires,
    expires_after_s: expiry.expires_after_s,
  )
}

/// Capture inherits the native LSP scope and never enters hooks or extensions.
fn observation_on(
  config: Config,
  seam: vet_policy.Seam,
) -> Option(observation.Door) {
  case lsp_on(config, seam) {
    None -> None
    Some(_) -> config.observation
  }
}
