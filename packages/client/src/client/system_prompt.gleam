//// Assembling and pinning the session's system prompt: the I/O half of
//// `prompt`.
////
//// The `prompt` package is pure by construction — it cannot read a file
//// or probe a kernel — so someone has to hand it a decoded pack and a
//// populated `Environment`. This module is that someone. It reads the
//// pack (the shipped default, or the file `LOOM_PROMPT_PACK` names),
//// gathers every environment field from a real source, renders once, and
//// pins the bytes into the reserved `prompt/` corner of the blackboard so
//// that every later boot of the same session sends exactly the string the
//// first one did.
////
//// ## Flow
////
//// `pinned_in` → `pack_source` → `render_pack` → `assemble` → `pin`
////
//// 1. `pinned_in` (or `pinned_for`, under an enforcement demand) reads the
////    pinned cell straight off the store before `api.open`, because no
////    writer exists yet.
//// 2. `assemble` chooses this boot's prompt: an explicit override, else the
////    pin, else a fresh render. The render is a thunk, so a resumed session
////    never runs it.
//// 3. A fresh render starts at `pack_source`, which reads the shipped pack or
////    the file the operator named, and `render_pack` decodes it and renders
////    it against `environment`.
//// 4. The instruction files in that environment come from `guidance`, which
////    calls `discover` and warns about a file it cannot use rather than
////    failing the boot.
//// 5. Once the session is open, `pin` (or `pin_for`) writes the text back
////    through `write`, and `write_provenance` records where it came from.
////
//// ## Why pinning, and why the bytes must not move
////
//// The rendered string sits behind a one-hour prompt-cache breakpoint,
//// written at 2× base input and read on every turn of every strand for
//// the rest of the session. Its economics rest entirely on the head not
//// moving. Every input to `render` is fixed at session open, but the
//// *sources* of those inputs are not: the agent may edit an
//// instruction file, the host's kernel may change under a restart, a
//// flag may differ. So the
//// assembled string is written once and read thereafter — re-deriving it
//// on resume is what would move the bytes. The enforcement demand is the
//// one exception because it changes whether those bytes tell the truth: its
//// identity is pinned beside the prompt, and a changed or legacy identity
//// deliberately pays one new render and cache write.
////
//// ## The order the pin has to survive
////
//// `wiring.Config.system` must hold the string *before* `api.open`, and
//// `api.open` is what stands the writer up. The cell is therefore read
//// straight off the session store before the tree boots — legal, because
//// no committer exists yet — and written back through
//// `api.put_reserved_fact` once the open has returned, so the commit is
//// journaled like every other. Read before, write after; the string
//// handed to the wiring is the same value either way.
////
//// ## The three ways a boot gets its prompt
////
//// `LOOM_SYSTEM_PROMPT` (an explicit operator override, which bypasses
//// the pack entirely), the pinned cell, or a fresh render — in that
//// order. An override is pinned too, so the session's durable record is
//// what was actually sent rather than what a pack would have produced.
////
//// ## What refuses a boot and what only warns
////
//// A pack that does not decode refuses the boot, worded, naming the file
//// and the fault: a silently-empty system prompt is the failure this
//// module exists to end, and so is a silently-*ignored* pack file. A pack
//// that renders to nothing refuses for the same reason. But a pack whose
//// `problems()` is non-empty — a dropped section, a misspelled
//// placeholder — only warns and runs. `decode` deliberately accepts more
//// than `problems` approves (`prompt/pack`'s own invariant), a mutated
//// pack that drops a section is still a valid pack, and turning a
//// slightly incomplete prompt into a dead server is the worse of the two
//// failures. The line between them is sharp: renders to nothing is
//// refused, renders to something is run and every complaint is reported.

import broker/exec.{type EnforcementDemand}
import broker/policy.{type SandboxPolicy}
import client/evolution/prompt as evolution_prompt
import core/corruption.{type CorruptionReport}
import core/json.{type JsonValue}
import core/register
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import prompt/default
import prompt/pack
import provider/profile.{type Profile}
import runtime/api.{type Runtime}
import session/session.{type Session}
import simplifile
import storage/storage

/// The reserved `fact.custom` key the assembled prompt and its enforcement
/// identity are pinned under. Keeping the two in one register makes their
/// behavioural relationship atomic across a failed boot.
/// `api.reserved_fact_key` covers it, so no model-reachable `put_fact` can
/// rewrite the operator's channel.
pub const system_key = "prompt/system"

/// The reserved key carrying the pinned prompt's provenance — where it
/// came from, the pack's version, and the pack's digest. Written for
/// attribution (a cache miss traced to a prompt change). One thing reads it
/// back for behaviour: `client/serve` asks whether a project router's pack is an
/// earlier one than this build ships (`pinned_version_in`).
pub const pack_key = "prompt/pack"

/// The reserved session pin for immutable exact-model prompt profiles.
/// Its separate shape leaves the existing prompt decoder and identity intact.
pub const profiles_key = "prompt/evolution-profiles"

/// Reads the map before the runtime starts. Absence means an old session or
/// a new session without a pin; `Some([])` is a durable selection of no profiles.
/// Corruption refuses boot rather than reconsulting changed catalogue state.
///
/// ## Examples
///
/// ```gleam
/// // system_prompt.pinned_profiles_in(opened)
/// ```
pub fn pinned_profiles_in(
  session: Session,
) -> Result(Option(List(Profile)), String) {
  use pin <- result.try(
    storage.get_register(session.store, register.FactCustom, profiles_key)
    |> result.map_error(fn(_) { "the pinned model profiles are unreadable" }),
  )

  // Decide how to handle pin {.
  case pin {
    None -> Ok(None)
    Some(storage.Register(value:, ..)) ->
      evolution_prompt.decode_map(value.payload) |> result.map(Some)
  }
}

/// Pins new-session selection through the native reserved fact capability.
/// The caller performs this before publishing any request-capable runtime.
///
/// ## Examples
///
/// ```gleam
/// // system_prompt.pin_profiles(runtime, approved_profiles)
/// ```
pub fn pin_profiles(
  runtime: Runtime,
  profiles: List(Profile),
) -> Result(Nil, String) {
  write(runtime, profiles_key, evolution_prompt.encode_map(profiles))
}

/// The environment variable naming a pack file to use instead of the
/// shipped default.
pub const pack_path_variable = "LOOM_PROMPT_PACK"

/// The environment variable holding a literal system prompt that
/// bypasses the pack entirely.
pub const override_variable = "LOOM_SYSTEM_PROMPT"

/// The largest single instruction file this module will read, applied
/// to each guidance file on its own. Well above any real guidance file
/// and well below what would trouble the boot process. This is the only
/// bound on guidance: what passes it reaches the prompt whole, as pi and
/// oh-my-pi render these files, so a file above it is not a guidance
/// file and is skipped with a warning rather than read into memory.
pub const max_guidance_file_bytes = 1_048_576

// --- the environment ------------------------------------------------------

/// Everything the harness knows about this host, gathered from real
/// sources by whoever boots. Each field's source, in order: the resolved
/// `--workspace`; `ffi_os.platform`; the shell jailed commands actually
/// run under (`exec.SpawnConfig.shell_path`); the tool registry's sorted
/// names and its ordered prompt snippets; `serve`'s `--best-effort`
/// demand paired with the `degraded` feature from a helper's hello; the
/// composed session base policy; and the session's instruction files,
/// from `guidance`.
///
/// Constructor invariant, and the only one that matters: **every field is
/// fixed for the life of the session.** Nothing here may be re-read per
/// turn, and nothing numeric belongs here at all — a millisecond, a token
/// count and a cost all arrive disguised as an `Int`.
pub type Host {
  Host(
    /// The workspace root, exactly as the policy and the tools see it.
    workspace: String,
    /// `os:type/0` and the machine architecture, raw from `ffi_os`.
    platform: #(String, String),
    /// The shell jailed commands run under.
    shell: String,
    /// The registered tool names (`tool.names`, already sorted).
    tools: List(String),
    /// The available-tools index: each registered tool's
    /// `prompt_snippet` in registration order, from `tool.snippets`,
    /// with the tools carrying none already left out.
    available_tools: List(String),
    /// The enforcement posture demanded of the helper.
    demand: EnforcementDemand,
    /// Whether a helper's hello advertised `degraded`.
    degraded: Bool,
    /// The session's composed base sandbox policy.
    base_policy: SandboxPolicy,
    /// The session's instruction files as one fenced document, from
    /// `guidance`, or `None` when the session carries none.
    guidance: Option(String),
  )
}

/// Builds the pack's `Environment` from a host. Every list field is
/// normalized on the way in by `pack.environment` itself, so a discovery
/// order here cannot reach the rendered bytes.
///
/// ## Examples
///
/// ```gleam
/// // pack.tools(system_prompt.environment(host)) == ["bash", "grep"]
/// ```
///
pub fn environment(host: Host) -> pack.Environment {
  pack.environment(
    workspace: host.workspace,
    platform: platform(host.platform),
    shell: host.shell,
    tools: host.tools,
    available_tools: host.available_tools,
    enforcement: enforcement(host.demand, host.degraded),
    network: posture(host.base_policy.network),
    protected_paths: host.base_policy.protected,
    repository_guidance: host.guidance,
  )
}

/// The platform label the prompt carries, from `ffi_os.platform`'s raw
/// pair: the OS name with the two that would puzzle a reader renamed, and
/// the architecture cut to its leading component and spelled the way the
/// world spells it.
///
/// ## Examples
///
/// ```gleam
/// assert system_prompt.platform(#("linux", "x86_64-pc-linux-gnu"))
///   == "linux/x86_64"
/// ```
///
/// ```gleam
/// assert system_prompt.platform(#("darwin", "aarch64-apple-darwin23"))
///   == "macos/arm64"
/// ```
///
pub fn platform(raw: #(String, String)) -> String {
  let #(os, architecture) = raw

  // Decide how to handle let os =  os {.
  let os = case os {
    "darwin" -> "macos"
    "nt" -> "windows"
    other -> other
  }

  // Decide how to handle let architecture =  string.split_once(architecture, on: "-") {.
  let architecture = case string.split_once(architecture, on: "-") {
    Ok(#(head, _rest)) -> head
    Error(Nil) -> architecture
  }

  // Decide how to handle let architecture =  architecture {.
  let architecture = case architecture {
    "aarch64" -> "arm64"
    "amd64" -> "x86_64"
    other -> other
  }

  os <> "/" <> architecture
}

/// The behavioural enforcement posture, from the pair the harness can
/// actually know at session open: the demand `serve` was started with,
/// and the coarse `degraded` flag a helper advertised in its hello.
///
/// Best effort was asked for explicitly, so it reports itself whatever
/// the helper says. Both strict demands refuse a degraded helper before
/// dispatch. A healthy platform demand says that the platform's mandatory
/// boundary is enforced while its explicitly reported portability gaps may
/// remain; full enforcement claims the stronger, gap-free posture.
///
/// ## Examples
///
/// ```gleam
/// assert system_prompt.enforcement(exec.FullEnforcement, True)
///   == pack.DegradedRefusing
/// ```
///
pub fn enforcement(
  demand: EnforcementDemand,
  degraded: Bool,
) -> pack.Enforcement {
  case demand, degraded {
    exec.BestEffort, _ -> pack.BestEffort
    exec.PlatformEnforcement, True -> pack.DegradedRefusing
    exec.PlatformEnforcement, False -> pack.PlatformEnforced
    exec.FullEnforcement, True -> pack.DegradedRefusing
    exec.FullEnforcement, False -> pack.FullyEnforced
  }
}

/// The network posture, mirrored from the composed base policy. The
/// proxy address is dropped on purpose — it changes nothing an agent
/// does, and the pack has nowhere to put it. Loopback is posted as
/// blocked: it reaches no external network, and nothing in Loom selects
/// it, so the pack has no wording for it.
///
/// ## Examples
///
/// ```gleam
/// assert system_prompt.posture(policy.NetworkOff) == pack.NetworkBlocked
/// ```
///
pub fn posture(network: policy.NetworkPolicy) -> pack.NetworkPosture {
  case network {
    policy.NetworkOff | policy.NetworkLoopback -> pack.NetworkBlocked
    policy.NetworkProxy(allow:, deny: _, ..) -> pack.NetworkProxied(allow:)
    policy.NetworkFull -> pack.NetworkOpen
  }
}

// --- loading and rendering a pack -----------------------------------------

/// Where this boot's prompt came from, for wording errors and warnings.
pub type Origin {
  /// The pack compiled into this build (`prompt/default.source`).
  Shipped

  /// A pack file named by `LOOM_PROMPT_PACK`.
  PackFile(path: String)

  /// Pack source text handed to the session by its host (`Settings.pack`),
  /// never read from the environment. `label` is a short phrase that
  /// finishes the sentence "the prompt pack ..." for a person, such as
  /// "provided by arm 3f2a".
  Provided(label: String)

  /// `LOOM_SYSTEM_PROMPT`: no pack was consulted at all.
  Override

  /// The pinned cell from an earlier boot of this session.
  Pinned
}

/// One rendered prompt and what a person needs to know about it.
///
/// Constructor invariants: `text` is non-empty and whitespace-trimmed
/// (`render_pack` refuses anything else); `version` and `digest` are the
/// pack's own; every entry of `warnings` is a finished sentence about
/// something imperfect that was *not* fatal.
pub type Rendered {
  Rendered(
    text: String,
    origin: Origin,
    version: String,
    digest: String,
    warnings: List(String),
  )
}

/// Reads the pack source this boot should use: the file
/// `LOOM_PROMPT_PACK` names, or the shipped default. An unreadable file
/// refuses rather than falling back — an operator who pointed at a pack
/// and silently got the default one would never find out.
///
/// ## Examples
///
/// ```gleam
/// // system_prompt.pack_source(option.None)
/// // -> Ok(#(system_prompt.Shipped, default.source))
/// ```
///
pub fn pack_source(path: Option(String)) -> Result(#(Origin, String), String) {
  case path {
    None -> Ok(#(Shipped, default.source))
    Some(path) ->
      case simplifile.read(path) {
        Ok(text) -> Ok(#(PackFile(path:), text))
        Error(error) -> Error(unreadable_pack(path, error))
      }
  }
}

/// Establishes unreadable pack for the caller, keeping its validation and result policy at this boundary.
fn unreadable_pack(path: String, error: simplifile.FileError) -> String {
  pack_path_variable
  <> " names a prompt pack that could not be read: "
  <> path
  <> ": "
  <> string.inspect(error)
}

/// Decodes a pack and renders it against a host. A pack that does not
/// decode, and a pack that renders to nothing, are both refusals worded
/// for a person and naming the pack; a pack `problems` complains about
/// still renders, and each complaint comes back as a warning.
///
/// ## Examples
///
/// ```gleam
/// // system_prompt.render_pack(system_prompt.Shipped, default.source, host)
/// // -> Ok(system_prompt.Rendered(text: "You are an agent ...", ..))
/// ```
///
pub fn render_pack(
  origin: Origin,
  source: String,
  host: Host,
) -> Result(Rendered, String) {
  use decoded <- result.try(
    pack.decode(source)
    |> result.map_error(fn(report) {
      "the prompt pack "
      <> named(origin)
      <> " is corrupt: "
      <> corruption.describe(report)
    }),
  )
  let text = pack.render(decoded, environment(host))

  // Decide how to handle string.trim(text) {.
  case string.trim(text) {
    "" ->
      Error(
        "the prompt pack "
        <> named(origin)
        <> " rendered an empty system prompt; refusing to run without one",
      )
    _ ->
      Ok(Rendered(
        text:,
        origin:,
        version: decoded.version,
        digest: decoded.digest,
        warnings: list.map(pack.problems(decoded), fn(problem) {
          "the prompt pack "
          <> named(origin)
          <> " is incomplete: "
          <> describe_problem(problem)
        }),
      ))
  }
}

/// How one pack problem reads on a warning line.
///
/// ## Examples
///
/// ```gleam
/// assert system_prompt.describe_problem(pack.MissingSection("conduct"))
///   == "the section `conduct` is missing"
/// ```
///
pub fn describe_problem(problem: pack.Problem) -> String {
  case problem {
    pack.MissingSection(name:) -> "the section `" <> name <> "` is missing"
    pack.UnknownPlaceholder(section:, name:) ->
      "the section `"
      <> section
      <> "` uses `{"
      <> name
      <> "}`, which nothing binds; it renders empty"
  }
}

/// How an origin reads inside a sentence.
///
/// ## Examples
///
/// ```gleam
/// assert system_prompt.named(system_prompt.PackFile("/etc/loom.pack"))
///   == "/etc/loom.pack"
/// ```
///
pub fn named(origin: Origin) -> String {
  case origin {
    Shipped -> "shipped with this build"
    PackFile(path:) -> path
    Provided(label:) -> label
    Override -> override_variable
    Pinned -> system_key
  }
}

// --- the assembled prompt -------------------------------------------------

/// The prompt this boot will send, and whether it still needs pinning.
///
/// Constructor invariants: `text` is what every generation of every
/// strand in the session sends as `system`, byte for byte; `fresh` is
/// `True` exactly when the pinned cell does not already hold `text`, and
/// is what `pin` acts on.
pub type Assembled {
  Assembled(
    text: String,
    origin: Origin,
    version: String,
    digest: String,
    warnings: List(String),
    fresh: Bool,
  )
}

/// Chooses this boot's prompt from the three sources, in precedence
/// order: an explicit `LOOM_SYSTEM_PROMPT` override, then the pinned
/// cell, then a fresh render.
///
/// The override beats the pin because setting it is a deliberate
/// session-level act, and the design already prices one such act at one
/// cache write. The pin beats a render because re-deriving from mutable
/// inputs is what moves the bytes.
///
/// `render` is a thunk so that a resumed session pays nothing for it: no
/// pack file is read, no instruction file is read, and no helper is
/// spawned to ask whether this host is degraded.
///
/// ## Examples
///
/// ```gleam
/// // system_prompt.assemble(
/// //   pinned: Some("pinned bytes"),
/// //   override: None,
/// //   render: never_called,
/// // )
/// ```
///
pub fn assemble(
  pinned pinned: Option(String),
  override override: Option(String),
  render render: fn() -> Result(Rendered, String),
) -> Result(Assembled, String) {
  // Decide how to handle explicit(override), pinned {.
  case explicit(override), pinned {
    Some(text), _ ->
      Ok(Assembled(
        text:,
        origin: Override,
        version: "",
        digest: pack.fingerprint(text),
        warnings: [],
        fresh: pinned != Some(text),
      ))
    None, Some(text) ->
      Ok(Assembled(
        text:,
        origin: Pinned,
        version: "",
        digest: pack.fingerprint(text),
        warnings: [],
        fresh: False,
      ))
    None, None -> {
      use rendered <- result.try(render())
      Ok(Assembled(
        text: rendered.text,
        origin: rendered.origin,
        version: rendered.version,
        digest: rendered.digest,
        warnings: rendered.warnings,
        fresh: True,
      ))
    }
  }
}

// An override of whitespace is no override: an empty `system` block is
// worse than none, and it is how a profile that exports the variable
// unconditionally would silently disable the pack.

/// Establishes explicit for the caller, keeping its validation and result policy at this boundary.
fn explicit(override: Option(String)) -> Option(String) {
  case override {
    Some(text) ->
      case string.trim(text) {
        "" -> None
        _ -> Some(text)
      }
    None -> None
  }
}

// --- the pinned cell ------------------------------------------------------

/// The version of the pack the pinned prompt was rendered from, or `None` when
/// the session has no such record or its prompt came from an operator's
/// override, which has no version. A record of another shape reads as none: it
/// is attribution, and a session must not fail to open over it.
///
/// ## Examples
///
/// ```gleam
/// // system_prompt.pinned_version_in(opened) == Ok(Some("loom-router-23"))
/// ```
pub fn pinned_version_in(session: Session) -> Result(Option(String), String) {
  use found <- result.map(
    storage.get_register(session.store, register.FactCustom, pack_key)
    |> result.map_error(fn(error) {
      "the pinned prompt's version is unreadable: " <> string.inspect(error)
    }),
  )

  // An empty version is what an override records.
  case found {
    Some(storage.Register(value:, ..)) ->
      case value.payload {
        json.Object(fields:) ->
          case list.key_find(fields, "version") {
            Ok(json.String(value: "")) -> None
            Ok(json.String(value:)) -> Some(value)
            Ok(_) | Error(Nil) -> None
          }
        _ -> None
      }
    None -> None
  }
}

// The old release wrote the text as a bare JSON string. A bound value keeps
// the text and the only mutable host fact that can make it untruthful in one
// register, so no partial commit can pair one demand with another's words.
type PinnedValue {
  Legacy(text: String)
  Bound(text: String, enforcement: String)
}

/// Reads the pinned prompt straight off an open session store, before
/// any writer exists. This is the read half of the ordering constraint:
/// `wiring.Config.system` has to hold the string before `api.open`, and
/// `api.open` is what stands the writer up.
///
/// ## Examples
///
/// ```gleam
/// // system_prompt.pinned_in(opened) == Ok(option.None)
/// ```
///
pub fn pinned_in(session: Session) -> Result(Option(String), String) {
  use pinned <- result.try(pinned_value_in(session))
  Ok(option.map(pinned, pinned_text))
}

/// Reads a pinned prompt only when it was rendered for this enforcement
/// demand. A legacy pin has no enforcement identity and is treated like no
/// pin, as is a pin made under a different demand: the boot re-renders once
/// and records the current identity rather than sending stale, stronger
/// sandbox claims to the model.
///
/// Corrupt identity is different from absence. It refuses the boot rather
/// than silently replacing evidence that the harness-owned namespace was
/// written with a shape this version never produces.
///
/// ## Examples
///
/// ```gleam
/// // system_prompt.pinned_for(opened, exec.PlatformEnforcement)
/// // == Ok(option.Some("You are an agent ..."))
/// ```
pub fn pinned_for(
  session: Session,
  demand: EnforcementDemand,
) -> Result(Option(String), String) {
  use pinned <- result.try(pinned_value_in(session))
  let demand = demand_name(demand)

  // Decide how to handle pinned {.
  case pinned {
    None -> Ok(None)
    Some(Legacy(..)) -> Ok(None)
    Some(Bound(text:, enforcement:)) if enforcement == demand -> Ok(Some(text))
    Some(Bound(..)) -> Ok(None)
  }
}

/// Establishes pinned value in for the caller, keeping its validation and result policy at this boundary.
fn pinned_value_in(session: Session) -> Result(Option(PinnedValue), String) {
  case storage.get_register(session.store, register.FactCustom, system_key) {
    Error(error) ->
      Error("the pinned system prompt is unreadable: " <> string.inspect(error))
    Ok(None) -> Ok(None)
    Ok(Some(storage.Register(value:, ..))) ->
      decode_pinned(value.payload)
      |> result.map(Some)
      |> result.map_error(refuse_corrupt)
  }
}

/// Reads the pinned prompt through the live runtime — the same cell
/// `pinned_in` reads, after the tree is up. `api.fact` is the singular
/// read, which never consulted the reservation.
///
/// ## Examples
///
/// ```gleam
/// // system_prompt.pinned(runtime) == Ok(Some("You are an agent ..."))
/// ```
///
pub fn pinned(runtime: Runtime) -> Result(Option(String), String) {
  case api.fact(runtime, system_key) {
    Error(error) ->
      Error("the pinned system prompt is unreadable: " <> string.inspect(error))
    Ok(None) -> Ok(None)
    Ok(Some(payload)) ->
      decode_pinned(payload)
      |> result.map(pinned_text)
      |> result.map(Some)
      |> result.map_error(refuse_corrupt)
  }
}

/// Writes an unbound assembled prompt and its provenance into the reserved
/// `prompt/` cells, unless the pin already holds exactly these bytes. This is
/// the legacy-compatible primitive used by embeddings and migration tests;
/// production boot uses `pin_for` so enforcement identity is atomic with the
/// text.
/// The write goes through `api.put_reserved_fact`, so it is journaled
/// like every other commit; the matching read happened before the open,
/// when nothing owned the store.
///
/// A failed write refuses the boot. The alternative is a session running
/// on a prompt it did not record, whose next boot re-derives from inputs
/// that may since have moved — which is exactly what pinning exists to
/// prevent.
///
/// ## Examples
///
/// ```gleam
/// // system_prompt.pin(runtime, assembled) == Ok(Nil)
/// ```
///
pub fn pin(runtime: Runtime, assembled: Assembled) -> Result(Nil, String) {
  // Decide how to handle assembled.fresh {.
  case assembled.fresh {
    False -> Ok(Nil)
    True -> {
      use Nil <- result.try(write(
        runtime,
        system_key,
        json.String(assembled.text),
      ))
      write_provenance(runtime, assembled)
    }
  }
}

/// Pins the prompt and the enforcement demand it was rendered against in one
/// register. Production boot uses this paired form so a later boot can
/// distinguish a byte-stable resume from an enforcement change that must
/// re-render, without a failed write tearing identity away from text.
///
/// ## Examples
///
/// ```gleam
/// // system_prompt.pin_for(runtime, assembled, exec.PlatformEnforcement)
/// // == Ok(Nil)
/// ```
pub fn pin_for(
  runtime: Runtime,
  assembled: Assembled,
  demand: EnforcementDemand,
) -> Result(Nil, String) {
  // Decide how to handle assembled.fresh {.
  case assembled.fresh {
    False -> Ok(Nil)
    True -> {
      use Nil <- result.try(write(
        runtime,
        system_key,
        json.Object(fields: [
          #("text", json.String(assembled.text)),
          #("enforcement", json.String(demand_name(demand))),
        ]),
      ))
      write_provenance(runtime, assembled)
    }
  }
}

// Provenance may trail the behavioural write because it is diagnostic only:
// a failed provenance commit loses attribution, never the binding between the
// words a model reads and the demand the broker enforces.

/// Establishes write provenance for the caller, keeping its validation and result policy at this boundary.
fn write_provenance(
  runtime: Runtime,
  assembled: Assembled,
) -> Result(Nil, String) {
  write(
    runtime,
    pack_key,
    json.Object(fields: [
      #("origin", json.String(named(assembled.origin))),
      #("version", json.String(assembled.version)),
      #("digest", json.String(assembled.digest)),
    ]),
  )
}

/// Establishes demand name for the caller, keeping its validation and result policy at this boundary.
fn demand_name(demand: EnforcementDemand) -> String {
  case demand {
    exec.FullEnforcement -> "full"
    exec.PlatformEnforcement -> "platform"
    exec.BestEffort -> "best-effort"
  }
}

/// Establishes write for the caller, keeping its validation and result policy at this boundary.
fn write(
  runtime: Runtime,
  key: String,
  value: JsonValue,
) -> Result(Nil, String) {
  api.put_reserved_fact(runtime, key, value)
  |> result.map_error(fn(error) {
    "the system prompt could not be pinned to "
    <> key
    <> ": "
    <> string.inspect(error)
  })
}

// The pinned cell's total decoder accepts the old bare string and the current
// exact two-field record. Any other shape means something reached past the
// reservation, and re-rendering over it would hide exactly the thing worth
// seeing.

/// Establishes decode pinned for the caller, keeping its validation and result policy at this boundary.
fn decode_pinned(payload: JsonValue) -> Result(PinnedValue, CorruptionReport) {
  case payload {
    json.String(value:) -> Ok(Legacy(text: value))
    json.Object(fields:) -> decode_bound(fields, payload)
    other -> invalid_pinned(other)
  }
}

/// Establishes decode bound for the caller, keeping its validation and result policy at this boundary.
fn decode_bound(
  fields: List(#(String, JsonValue)),
  payload: JsonValue,
) -> Result(PinnedValue, CorruptionReport) {
  // Decide how to handle list.length(fields) == 2 {.
  case list.length(fields) == 2 {
    False -> invalid_pinned(payload)
    True -> {
      use text <- result.try(pinned_string_field(fields, "text", payload))
      use enforcement <- result.try(pinned_string_field(
        fields,
        "enforcement",
        payload,
      ))

      // Decide how to handle enforcement {.
      case enforcement {
        "full" | "platform" | "best-effort" -> Ok(Bound(text:, enforcement:))
        _ -> invalid_pinned(payload)
      }
    }
  }
}

/// Establishes pinned string field for the caller, keeping its validation and result policy at this boundary.
fn pinned_string_field(
  fields: List(#(String, JsonValue)),
  key: String,
  payload: JsonValue,
) -> Result(String, CorruptionReport) {
  case list.key_find(fields, key) {
    Ok(json.String(value:)) -> Ok(value)
    _ -> invalid_pinned(payload)
  }
}

/// Establishes invalid pinned for the caller, keeping its validation and result policy at this boundary.
fn invalid_pinned(payload: JsonValue) -> Result(a, CorruptionReport) {
  Error(corruption.report(
    at: "client/system_prompt.decode_pinned",
    on: system_key,
    expected: "a legacy prompt string or {text, enforcement} string record",
    context: string.inspect(payload),
  ))
}

fn pinned_text(pinned: PinnedValue) -> String {
  case pinned {
    Legacy(text:) | Bound(text:, ..) -> text
  }
}

fn refuse_corrupt(report: CorruptionReport) -> String {
  "the pinned system prompt is corrupt: " <> corruption.describe(report)
}

// --- reading the session's instruction files ------------------------------

/// The cross-tool instruction file documented at <https://agents.md/>:
/// plain Markdown, no required structure, read by every agent harness
/// that follows the convention. Loom treats it as the canonical file and
/// carries it first.
pub const agents_file = "AGENTS.md"

/// Loom's older, Claude-specific instruction file. It is carried after
/// `agents_file` because a repository that has both usually keeps the
/// cross-tool instructions in `AGENTS.md` and the additions here.
pub const claude_file = "CLAUDE.md"

/// The directories under the operator's home that may hold a global
/// `AGENTS.md`, in the order they are tried. `.agents` is the
/// tool-neutral location the convention suggests; `.loom` is the
/// launcher's own state root, the `~/.loom` that `tui/bootstrap`
/// resolves for sessions, tokens and logs.
pub const user_default_directories = [".agents", ".loom"]

/// Where one instruction file came from. This is the only thing about a
/// file the prompt says beyond its bytes, and it is what lets the model
/// tell a project's instructions from the operator's standing ones.
pub type GuidanceOrigin {
  /// A file in the workspace root, written by whoever wrote the
  /// repository. Project-authored data, framed as such.
  WorkspaceFile

  /// The operator's own global `AGENTS.md`, carried into every session
  /// ahead of whatever the workspace says. Trusted the way an explicit
  /// `--config` is trusted: it is the operator's file, not the
  /// workspace's.
  UserDefaultFile

  /// The instructions the operator wrote for the project this session belongs
  /// to (protocol-change/138). They are the operator's words, held in the
  /// daemon's catalogue and not in a file, so `path` names the project.
  ProjectInstructions

  /// The rules file the host owns (`client/proposals`), whose text a person
  /// approved one proposal at a time. It is carried after every other file,
  /// and framed as rules a reviewer accepted, not as the operator's own words
  /// and not as project text.
  ApprovedRule
}

/// One instruction file that will reach the prompt.
///
/// Constructor invariants: `path` is the file the bytes came from, named
/// in the prompt so a reader can go and check it; `text` is the file's
/// contents with surrounding whitespace trimmed and nothing else
/// changed; `origin` decides which of the two framings the block carries.
pub type GuidanceFile {
  GuidanceFile(path: String, origin: GuidanceOrigin, text: String)
}

/// The instruction files this session will carry, in the order the
/// prompt renders them, paired with a warning for every file that
/// existed but could not be used.
///
/// Three slots, rendered in this order. Slot one is the operator's
/// standing instructions: the global `AGENTS.md` looked up under
/// `user_default_directories` in order, the first location holding a
/// file winning. Slot two is the workspace's `AGENTS.md`; slot three the
/// workspace's `CLAUDE.md`. The layering is the one the cross-tool
/// convention settled on — what the operator always wants, then what
/// this project adds — so a session carries at most one
/// `UserDefaultFile` and it is never displaced by a project file.
///
/// Within the global lookup, only a path with *no file at all* lets the
/// search move on to the next directory. Anywhere, a file that exists
/// but is oversize or unreadable has spoken for its slot and earns a
/// warning rather than a substitute.
///
/// ## Examples
///
/// ```gleam
/// // system_prompt.discover(workspace: "/work", home: option.Some("/home/me"))
/// // -> #([
/// //   GuidanceFile("/home/me/.agents/AGENTS.md", UserDefaultFile, "# mine"),
/// //   GuidanceFile("/work/AGENTS.md", WorkspaceFile, "# project"),
/// // ], [])
/// ```
///
pub fn discover(
  workspace workspace: String,
  home home: Option(String),
) -> #(List(GuidanceFile), List(String)) {
  let #(standing, standing_notes) = discover_user(home)
  let #(files, notes) = discover_workspace(workspace)
  #(
    list.append(option.values([standing]), files),
    list.append(standing_notes, notes),
  )
}

/// The operator's standing instructions alone: slot one of `discover`,
/// read from the machine the operator's home is on.
///
/// Split from the workspace's files because the two are read on different
/// machines when a session's workspace is not where its owner is. The
/// operator's global `AGENTS.md` stays with the owner. The workspace's
/// files are the workspace's to read, and arrive as text.
///
/// ## Examples
///
/// ```gleam
/// // system_prompt.discover_user(option.Some("/home/me"))
/// // -> #(Some(GuidanceFile("/home/me/.agents/AGENTS.md", UserDefaultFile, "# mine")), [])
/// ```
///
pub fn discover_user(
  home: Option(String),
) -> #(Option(GuidanceFile), List(String)) {
  user_default(home)
}

/// The workspace's own instruction files alone: slots two and three of
/// `discover`, `AGENTS.md` and then `CLAUDE.md` unless the second is the
/// first's byte-identical copy.
///
/// ## Examples
///
/// ```gleam
/// // system_prompt.discover_workspace("/work")
/// // -> #([GuidanceFile("/work/AGENTS.md", WorkspaceFile, "# project")], [])
/// ```
///
pub fn discover_workspace(
  workspace: String,
) -> #(List(GuidanceFile), List(String)) {
  let #(agents, agents_notes) = workspace_slot(workspace, agents_file)
  let #(claude, claude_notes) = workspace_slot(workspace, claude_file)
  #(
    option.values([agents, distinct_from(claude, agents)]),
    list.append(agents_notes, claude_notes),
  )
}

/// The instruction files as the one document the prompt carries, with the
/// warnings passed through.
///
/// The rendering half of `guidance`, for a caller which gathered the files
/// from more than one place.
///
/// ## Examples
///
/// ```gleam
/// assert system_prompt.render_guidance([], ["a note"]) == #(None, ["a note"])
/// ```
///
pub fn render_guidance(
  files: List(GuidanceFile),
  notes: List(String),
) -> #(Option(String), List(String)) {
  case files {
    [] -> #(None, notes)
    [_, ..] -> #(Some(render_files(files)), notes)
  }
}

// A `CLAUDE.md` that is byte-identical to the `AGENTS.md` beside it is
// the same file under the convention's second name — this repository
// keeps its own that way, by `cp` — and carrying it twice would spend
// the guidance budget on a copy while the cut falls on something new.

/// Establishes distinct from for the caller, keeping its validation and result policy at this boundary.
fn distinct_from(
  claude: Option(GuidanceFile),
  agents: Option(GuidanceFile),
) -> Option(GuidanceFile) {
  case claude, agents {
    Some(second), Some(first) if second.text == first.text -> None
    _, _ -> claude
  }
}

/// The instruction files of a session as one document, with a warning
/// instead of a value when a file exists but cannot be used. What
/// reaches the prompt is this document whole, framed by the pack's own
/// fragments; the only judgment here is `max_guidance_file_bytes`,
/// applied per file.
///
/// No file at all is the ordinary case and says nothing.
///
/// ## Examples
///
/// ```gleam
/// // system_prompt.guidance(workspace: "/work", home: option.None)
/// // -> #(Some("<instructions origin=workspace path=/work/AGENTS.md>..."), [])
/// ```
///
pub fn guidance(
  workspace workspace: String,
  home home: Option(String),
) -> #(Option(String), List(String)) {
  let #(files, notes) = discover(workspace:, home:)
  render_guidance(files, notes)
}

/// The prompt block one instruction file renders as: the harness's own
/// fence, naming the file's origin and then its path, wrapped around the
/// file's bytes. The fence is written here rather than in the pack
/// because only this side knows which file it read, and it carries no
/// quotation marks so that a prompt compared or logged line by line
/// needs no unescaping to read.
///
/// ## Examples
///
/// ```gleam
/// // system_prompt.render_file(
/// //   system_prompt.GuidanceFile("/work/AGENTS.md", WorkspaceFile, "hi"),
/// // )
/// // -> "<instructions origin=workspace path=/work/AGENTS.md>\nhi\n</instructions>"
/// ```
///
pub fn render_file(file: GuidanceFile) -> String {
  "<instructions origin="
  <> origin_name(file.origin)
  <> " path="
  <> file.path
  <> ">\n"
  <> file.text
  <> "\n</instructions>"
}

/// Whether a pinned prompt says what a project tells its sessions now: it holds
/// the block as a render writes it, or no project's block when there is none.
///
/// ## Examples
///
/// ```gleam
/// assert system_prompt.carries_project("You are a router.", option.None)
/// ```
pub fn carries_project(prompt: String, now: Option(GuidanceFile)) -> Bool {
  case now {
    // The render tidied the whole prompt, so the block is tidied to be found.
    Some(file) -> string.contains(prompt, pack.tidy(render_file(file)))
    None ->
      !string.contains(
        prompt,
        "<instructions origin=" <> origin_name(ProjectInstructions) <> " path=",
      )
  }
}

/// How an origin reads in the fence the model sees. The pack's framing
/// prose is written against exactly these four words, so they are part of
/// the prompt's contract rather than a label anyone may reword.
///
/// ## Examples
///
/// ```gleam
/// assert system_prompt.origin_name(system_prompt.UserDefaultFile)
///   == "user-default"
/// assert system_prompt.origin_name(system_prompt.ApprovedRule)
///   == "approved-proposal"
/// ```
///
pub fn origin_name(origin: GuidanceOrigin) -> String {
  case origin {
    WorkspaceFile -> "workspace"
    UserDefaultFile -> "user-default"
    ProjectInstructions -> "project"
    ApprovedRule -> "approved-proposal"
  }
}

// A candidate path is one of three things, and only the first of them
// lets the lookup move on to the next location.
type Candidate {
  Absent
  Unusable(note: String)
  Present(text: String)
}

// A workspace slot: one named file in the workspace root, present,
// unusable or absent, with no fallback of any kind. The operator's
// standing instructions are a slot of their own, looked for once under
// the one name the cross-tool convention settled on; a second global
// file under a second name would only make the precedence harder to
// predict.

/// Establishes workspace slot for the caller, keeping its validation and result policy at this boundary.
fn workspace_slot(
  workspace: String,
  file: String,
) -> #(Option(GuidanceFile), List(String)) {
  let path = workspace <> "/" <> file

  // Decide how to handle candidate(path) {.
  case candidate(path) {
    Present(text:) -> #(
      Some(GuidanceFile(path:, origin: WorkspaceFile, text:)),
      [],
    )
    Unusable(note:) -> #(None, [note])
    Absent -> #(None, [])
  }
}

// The home directory is resolved the way the launcher resolves its state
// root, from `HOME`, and an unset `HOME` is reported rather than guessed
// at: the launcher refuses outright there, and this path only warns
// because a missing instruction file must never stop a session.
fn user_default(home: Option(String)) -> #(Option(GuidanceFile), List(String)) {
  case home {
    None -> #(None, [home_unset_warning()])
    Some(home) -> user_default_under(home, user_default_directories)
  }
}

/// Establishes user default under for the caller, keeping its validation and result policy at this boundary.
fn user_default_under(
  home: String,
  directories: List(String),
) -> #(Option(GuidanceFile), List(String)) {
  case directories {
    [] -> #(None, [])
    [directory, ..rest] ->
      user_default_at(
        home,
        home <> "/" <> directory <> "/" <> agents_file,
        rest,
      )
  }
}

/// Establishes user default at for the caller, keeping its validation and result policy at this boundary.
fn user_default_at(
  home: String,
  path: String,
  rest: List(String),
) -> #(Option(GuidanceFile), List(String)) {
  case candidate(path) {
    Present(text:) -> #(
      Some(GuidanceFile(path:, origin: UserDefaultFile, text:)),
      [],
    )
    Unusable(note:) -> #(None, [note])
    Absent -> user_default_under(home, rest)
  }
}

fn candidate(path: String) -> Candidate {
  case simplifile.file_info(path) {
    Error(_absent) -> Absent
    Ok(info) -> sized_candidate(path, info)
  }
}

fn sized_candidate(path: String, info: simplifile.FileInfo) -> Candidate {
  case info.size > max_guidance_file_bytes {
    True -> Unusable(note: oversize_warning(path))
    False -> read_candidate(path)
  }
}

fn read_candidate(path: String) -> Candidate {
  case simplifile.read(path) {
    Ok(text) -> Present(text: string.trim(text))
    Error(error) -> Unusable(note: unreadable_warning(path, error))
  }
}

fn render_files(files: List(GuidanceFile)) -> String {
  files
  |> list.map(render_file)
  |> string.join("\n\n")
}

fn home_unset_warning() -> String {
  "HOME is not set, so no user-level "
  <> agents_file
  <> " could be looked up for this session"
}

fn oversize_warning(path: String) -> String {
  path
  <> " is larger than "
  <> int.to_string(max_guidance_file_bytes)
  <> " bytes and was not read as repository guidance"
}

fn unreadable_warning(path: String, error: simplifile.FileError) -> String {
  path
  <> " is unreadable and was left out of the system prompt: "
  <> string.inspect(error)
}
