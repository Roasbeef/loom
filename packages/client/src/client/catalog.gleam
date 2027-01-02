//// The model catalogue: named model configurations plus role routing,
//// read from a `loom.toml` file (or assembled from the environment) and
//// used three ways — to build the provider gateway's registry, to
//// answer the protocol's `models` command, and to resolve `set_config`
//// model switches by catalogue *name* instead of raw provider facts.
//// The same file optionally carries the MCP server tables code mode
//// exposes as generated `cap/mcp/<name>` modules, and the language
//// server tables the `lsp_*` tools are served from (ADR-015 §6).
////
//// The catalogue is a thin, declarative front-end over the registry the
//// provider gateway already has: each `[models.<name>]` entry becomes
//// one registered provider endpoint (the entry name doubling as the
//// provider name, so the durable `{provider, model_id}` identity a
//// strand stores is exactly `{catalogue-name, model_id}`), and the
//// `[roles]` table becomes the gateway's ordered fallback chains. No
//// dispatch mechanics live here.
////
//// ## Flow
////
//// `parse` → `parse_models` → `parse_roles` → `parse_profiles` → `parse_mcp_servers`
//// → `select_profile` → `select_model` → `gateway`
////
//// 1. `parse` uses `parse_with_document` to read the TOML and check the
////    top-level keys with `known_keys`, requiring `[models]` and `[roles]`.
////    Session loading keeps that document for the remaining table readers.
//// 2. `parse_models` turns each entry into a `CatalogModel` through
////    `parse_model`, `parse_pricing` and `validate_auth`.
//// 3. `parse_roles` resolves each role's chain of names against those models,
////    with `parse_chain` refusing a dangling name.
//// 4. `parse_profiles` reads the optional `[profiles.<name>.roles]` tables. Each
////    is checked with the same `parse_role_table` as `[roles]`, then laid over
////    the default role set by `override_roles`, so a profile in the result is a
////    complete role set. A profile may also carry a sandbox preset
////    (`profile_sandbox`), a tool ceiling (`profile_tools`) and an approval
////    ceiling (`profile_ceiling`), each replacing or bounding the file-level
////    value for a session on that profile; `chosen` finds the profile again
////    where a session is composed.
//// 5. `parse_mcp_servers` reads the optional server tables, and
////    `mcp_server_name` holds each key to the import grammar.
//// 6. `parse_tools`, `parse_workspace` and `parse_advisor` keep standalone
////    text readers; `tools_from_document`, `workspace_from_document` and
////    `advisor_from_document` let the host share its already parsed document.
//// 7. `find`, `main_model`, `routed_roles`, `profile_names`, `model_keys`,
////    `select_profile` and `select_model` answer lookups over the result.
////    `select_profile` is how a session takes a profile: it returns the
////    catalogue with that profile's roles in place of the default ones.
////    `select_model` is applied after it for a session pinned to one model
////    (protocol-change/080): it replaces the main role's chain with that entry alone.
////    `retargets` compares two such catalogues and says which strand-bearing
////    roles changed their head, through `role_head`, which is what a live
////    profile switch moves strands by (protocol-change/082).
//// 8. `gateway` registers each entry as a provider through `provider_config`
////    and `priced`, then routes every role's chain with `resolved`.
////
//// ## The file format
////
//// A TOML document with two required top-level tables and one optional
//// one (see `docs/examples/loom.toml` for a worked, commented example):
////
//// ```toml
//// [models.<name>]
//// dialect = "anthropic" | "openai" | "gemini" | "openai-responses" | "codex-subscription" | "claude-agent"
//// command = ["node", "/opt/claude-agent-acp/dist/index.js"] # required only for claude-agent
//// auth = "api-key" | "codex"        # required for Responses or subscription
//// profile = "default"               # required only for codex-subscription
//// base_url = "https://..."           # optional; dialect default used
//// api_key_env = "SOME_API_KEY"       # env var *name*, never a value
//// model_id = "provider-model-id"
//// context_window = 200000
//// max_output_tokens = 32000
//// thinking = "off"                   # off|low|medium|high|xhigh|max|unsupported
//// vision = false                     # optional override; GLM-5.3 defaults to false
//// max_images = 8                     # positive request-wide image limit
////
//// [models.<name>.pricing]            # optional; US dollars per million
//// input = 3.00                       # tokens, the unit providers publish
//// output = 15.00
//// cache_read = 0.30                  # optional; defaults to `input`
//// cache_write = 3.75                 # optional; defaults to `input`
////
//// [roles]
//// main = ["<name>", "<fallback-name>", ...]
//// # likewise: subagent, plan, summarize, vision, advisor
////
//// [profiles.<name>.roles]            # optional; one table per profile
//// main = ["<name>"]                  # replaces the default `main` chain;
////                                    #   roles it omits keep the default
////
//// [mcp.<name>]                       # optional; one table per server
//// command = ["server-binary", "arg"] # stdio server argv (or url = "https://...")
//// api_key_env = "SOME_API_KEY"       # optional; env var *name*
//// # url = "https://mcp.example/mcp"  # remote Streamable HTTP server
//// # auth = "bearer"                  # none | bearer | macaroon | oauth
//// # client_id = "public-client-id"   # optional when auth = "oauth"
////
//// [lsp.<name>]                       # optional; one table per server
//// command = ["gopls"]                # argv, never a shell string
//// extensions = [".go"]               # this server owns these, alone
//// root_markers = ["go.mod"]          # nearest ancestor holding one
//// project = "read-only"              # read-only (default) | writable
//// readable = ["~/go/pkg/mod"]        # optional extra roots: absolute,
//// writable = ["/srv/cache"]          #   ~/-relative or <cache>/-relative
//// env = ["GOFLAGS"]                  # optional; env var *names*
//// cache_env = { XDG_CACHE_HOME = "xdg" } # optional; a private cache,
////                                    #   <cache>/loom/lsp/<name>/xdg
//// language_id = "go"                 # optional; default: the first
////                                    #   extension without its dot
//// qualifier_separators = ["."]       # optional; default ["."]
//// module_case = "as-written"         # as-written (default) | snake
//// hint = "Qualify as pkg.Name"       # optional; one line, <= 200 bytes
////
//// [[rule]]                           # optional; see `client/rules`
//// name = "schema-gate"
//// triggers = ["ALTER TABLE"]
//// body = "Run the schema gate first."
////
//// [tools]                            # optional; see `parse_tools`
//// network = "full"                   # full (default) | off
//// env = ["GH_TOKEN"]                 # host env var *names*
//// [tools.set]
//// GH_CONFIG_DIR = "/home/me/.config/gh"
////
//// [advisor]                          # optional; see `parse_advisor`
//// tools = ["fs_read", "grep"]        # what the advisor may read with
//// feed_every_steps = 20              # steps inside a run before a feed
//// block_cooldown_reviews = 2         # reviews a delivered block silences
////
//// [workspace]                        # optional; see `parse_workspace`
//// mounts = [{ path = "/srv/data", access = "ro" }]
//// go_cache_limit_mib = 10240         # Go build cache size that triggers a retire
//// go_module_mirror = "/home/me/go/pkg/mod"   # host module cache, read-only
//// ```
////
//// The `[[rule]]` tables are the triggered project rules and are parsed
//// by `client/rules`, not here — but they are *named* here, in the
//// top-level key check, because top-level strictness has to live in one
//// parser or a typoed table name would be refused by neither.
////
//// API keys never live in the file: `api_key_env` names an environment
//// variable, which the provider secret store reads at dispatch — the
//// same missing-key-fails-in-band story as the env-only configuration.
//// An MCP server's `api_key_env` is the same discipline at spawn time:
//// the *name* is read from the host environment when the server process
//// starts and injected into its child environment under that name.
////
//// The `[mcp.<name>]` table key becomes the `cap/mcp/<name>` Gleam
//// module a code-mode program imports, so it must be a single legal
//// lowercase-ASCII identifier segment (`[a-z][a-z0-9_]*`, no slashes) —
//// the same grammar `codemode/vet/policy` holds every import to, which
//// is where the check is borrowed from. There is no CLI surface, no
//// auto-discovery, and no live reload: an operator editing this file
//// and restarting the server *is* the trust decision.
////
//// An `[lsp.<name>]` table is a language profile, and it is not decoded
//// here: `client/lsp/profile` owns the one decoder, which an extension
//// manifest's profiles will go through too (ADR-016 §1). Its key follows
//// the `[mcp.<name>]` grammar, so one server name reads the same
//// wherever the harness prints it. The table is the language server's
//// whole authority: its `readable` and `writable` roots are what the
//// jail adds beyond the project, which is why they are operator-written
//// and never model-supplied, why a relative path or a `..` component is
//// refused, and why each extension has exactly one owning server. A
//// `~/` or `<cache>/` root stays unexpanded in the parsed value, keeping
//// `parse` a pure function of the text; `profile.expand_path` resolves
//// it against the daemon's own `HOME` and cache directory when the
//// servers are loaded.
////
//// Parsing is total and strict: any malformed document, unknown key,
//// unknown dialect/role, or dangling chain name is a worded `Error`
//// the server prints on its documented halt path — never a crash, and
//// never a silently-ignored typo. Per-model `headers` are recognized
//// but refused: the provider registry has no header slot yet (recorded
//// as a spec gap), and Baseten's OpenAI-compatible endpoints need only
//// the bearer key this format already carries.

import broker/policy.{type MountAccess, MountReadOnly, MountReadWrite}
import client/approval_ceiling
import client/daemon/limits as daemon_limits
import client/directory/settings as directory_settings
import client/distribution
import client/executors
import client/host_glob
import client/lsp/profile.{type LspServer}
import client/orchestrators
import client/peer_defaults
import client/pools
import client/spawners
import client/untrusted_config
import client/workspaces
import codemode/vet/policy as vet_policy
import core/clock.{type Clock}
import core/path_segments
import gleam/bool
import gleam/dict.{type Dict}
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri
import provider/gateway as provider_gateway
import provider/http.{type Transport}
import provider/image_budget
import provider/model
import provider/pricing
import provider/secret.{type SecretStore}
import storage/catalogue as stored_catalogue
import tom

/// Which wire adapter an entry speaks. A subscription dialect carries its
/// validated profile name, keeping it separate from API-key configuration.
pub type Dialect {
  /// The Anthropic Messages API.
  Anthropic

  /// An OpenAI-compatible chat-completions API (OpenAI itself, Baseten,
  /// and every other endpoint speaking that dialect).
  OpenAiCompatible

  /// The public OpenAI Responses API with API-key authentication.
  OpenAiResponses

  /// The native ChatGPT subscription Responses backend. `profile` is
  /// a protected login profile name of 1-64 portable ASCII characters,
  /// beginning with a letter or digit, never a token.
  CodexSubscription(profile: String)

  /// A signed-in Claude agent this daemon starts and drives over the Agent
  /// Client Protocol. `command` is the program and its arguments, never a
  /// shell string; the entry's `api_key_env` names the login token.
  ClaudeAgent(command: List(String))

  /// The Gemini `generateContent` API (Google AI Studio keys against the
  /// Gemini Developer API).
  Gemini
}

/// Whether a dialect's requests carry the caller's output limit on the wire.
pub type OutputCap {
  /// The adapter sends the limit, so the provider stops generating at it.
  CapSent

  /// The adapter sends no limit, so the answer's length is the model's
  /// choice and only an estimate can bound it.
  CapNotSent
}

/// One named catalogue entry: everything needed to register the model's
/// endpoint and to resolve it as a dispatch identity.
///
/// Constructor invariants: `name` is unique within the catalogue and is
/// the provider name durable identities store; `base_url` has no
/// trailing slash (Anthropic: the host root; OpenAI-compatible: the API
/// root ending in `/v1`); for subscription entries, `base_url` and
/// `api_key_env` are empty internal placeholders and their config keys are
/// forbidden. An agent entry's `base_url` is empty too, since a program has no
/// address. Otherwise `api_key_env` is an environment variable *name*,
/// never a key value; `context_window` and `max_output_tokens`
/// are positive token counts.
pub type CatalogModel {
  CatalogModel(
    /// The catalogue name — the handle `set_config` switches by.
    name: String,
    /// Which adapter dialect the endpoint speaks.
    dialect: Dialect,
    /// The endpoint root, no trailing slash; empty for subscription entries.
    base_url: String,
    /// The environment variable holding the API key; empty for subscriptions.
    api_key_env: String,
    /// The provider's own model identifier.
    model_id: String,
    /// Tokens of context the model accepts (drives overflow detection).
    context_window: Int,
    /// The default output ceiling per request.
    max_output_tokens: Int,
    /// The static thinking level requests to this entry ask for.
    thinking: model.ThinkingLevel,
    /// What the endpoint charges, if the operator wrote it down. `None`
    /// is an unpriced model, whose usage records keep a zero cost.
    pricing: Option(pricing.Pricing),
    /// Whether the endpoint reads image blocks (`vision` in the
    /// catalogue; known model defaults apply before the legacy `ReadsImages`).
    vision: ImageReading,
    /// Maximum image blocks per request, including retained history.
    max_images: Int,
    /// An explicit Responses cybersecurity program; absent uses server defaults.
    cyber_access: Option(model.CyberAccessProgram),
    /// An explicit Responses serving tier; absent uses provider defaults.
    service_tier: Option(model.ResponsesServiceTier),
  )
}

/// Whether a catalogue entry's endpoint reads images at all.
///
/// Two variants rather than a `Bool` field because the polarity of a
/// boolean is a thing every reader must carry in their head; a name
/// reads at the case arm (`ReadsImages` cannot be got backwards).
///
/// An explicit `vision` declaration overrides the built-in model fact.
/// GLM-5.3 is text-only; GLM-5.3-Flash is a distinct model that reads images.
/// Unknown identifiers retain the legacy image-capable default, since an
/// OpenAI-compatible model listing does not establish vision capability.
pub type ImageReading {
  /// The endpoint reads image blocks.
  ReadsImages

  /// The endpoint does not read images; image-bearing requests must
  /// route through the `vision` chain or be refused at admission.
  TextOnly
}

/// One configured MCP server: the stdio process or remote HTTP endpoint
/// code mode reaches as the generated `cap/mcp/<name>` module.
///
/// Constructor invariants: `name` is unique within the catalogue and is
/// a legal lowercase-ASCII module segment (`[a-z][a-z0-9_]*`), because
/// it becomes the `cap/mcp/<name>` module name a program imports;
/// `target` is either a stdio `command` (non-empty argv of non-empty
/// strings with optional `api_key_env` variable *name*) or a remote HTTP
/// `url` (validated absolute HTTP/HTTPS endpoint without userinfo or
/// fragment) with its `McpHttpAuth`.
pub type McpServer {
  McpServer(
    /// The table key — the `<name>` in `cap/mcp/<name>`.
    name: String,
    /// How the server is reached and authenticated.
    target: McpTarget,
    /// Where the server answers for a session whose workspace is on an
    /// executor. A local session ignores it and starts every server here.
    runs_on: McpPlacement,
  )
}

/// How Loom reaches a configured `[mcp.<name>]` server.
pub type McpTarget {
  /// A child OS process spawned over stdio with `command` (executable first)
  /// and optional `api_key_env` injected into its environment under the same
  /// variable name.
  McpStdio(
    /// The stdio server's argv, executable first.
    command: List(String),
    /// The environment variable holding the server's API key, if any.
    api_key_env: Option(String),
  )

  /// A remote Streamable HTTP endpoint at `url`, authenticated by `auth`.
  McpHttp(
    /// Absolute `http://` or `https://` endpoint URL without userinfo or fragment.
    url: String,
    /// How outbound HTTP requests to `url` are authenticated.
    auth: McpHttpAuth,
  )
}

/// How a remote HTTP `[mcp.<name>]` server authenticates its requests.
pub type McpHttpAuth {
  /// No `Authorization` header is sent.
  McpNoAuth

  /// `Authorization: Bearer <secret>`, resolved from `api_key_env`.
  McpBearerAuth(
    /// The secret-store / environment variable name holding the bearer token.
    api_key_env: String,
  )

  /// `Authorization: Macaroon <secret>`, resolved from `api_key_env`.
  McpMacaroonAuth(
    /// The secret-store / environment variable name holding the macaroon.
    api_key_env: String,
  )

  /// An OAuth 2.1 authorization-code + PKCE grant stored under `<name>`.
  McpOAuth(
    /// Optional pre-registered OAuth client identifier; `None` selects
    /// Dynamic Client Registration (RFC 7591).
    client_id: Option(String),
  )
}

/// Where an `[mcp.<name>]` server answers for a session whose workspace is on
/// an executor (`runs_on`). A session whose workspace is local starts every
/// configured server on its own daemon, whatever this says.
pub type McpPlacement {
  /// The orchestrator spawns the server with the key it holds, and a program
  /// on the executor reaches it through the owner port. The default.
  RunsOnOrchestrator

  /// The executor runs the server from its own `[mcp.<name>]` table, beside
  /// the checkout. This side only expects it there.
  RunsOnExecutor
}

/// How this host's jailed tool shells reach the network.
///
/// Network access is independent of filesystem access. Development sessions
/// permit ordinary network tools; an operator can explicitly select offline
/// or limit egress to named hosts.
pub type ToolNetwork {
  /// No egress at all, selected by configuration or `--network off`.
  ToolNetworkOff

  /// Unrestricted egress for every jailed tool shell, which is what
  /// makes `gh`, `git fetch` and `curl` work inside the jail.
  ToolNetworkFull

  /// Egress only to the hosts `allow` names, minus the hosts `deny` names,
  /// leaving through the helper's per-execution proxy while direct
  /// sockets stay blocked. The lists hold host globs as the operator
  /// wrote them: a bare lowercase hostname, `*.domain.tld`, or the lone
  /// `*`. `allow = ["*"]` with a named `deny` is default-allow with
  /// exceptions; a named `allow` is default-deny. With neither list the
  /// posture admits nothing.
  ToolNetworkProxy(allow: List(String), deny: List(String))
}

/// Whether the language-server queries are also offered as top-level
/// tools.
///
/// The queries always reach a model through `cap/lsp` in code mode. A
/// consumer whose agents call tools directly, with no code mode, has no
/// path to them, so the registry can carry five of them as well
/// (`tools/lsp_query`). They are off by default because the tool array is
/// the cached prefix of every request, and a host that never opted in
/// should not pay for definitions it did not ask for.
pub type LspTools {
  /// The default: no `lsp_*` tool is registered.
  LspToolsOff

  /// `lsp_definition`, `lsp_references`, `lsp_hover`, `lsp_symbols` and
  /// `lsp_diagnostics` are registered, on a host that has a language
  /// server to ask.
  LspToolsOn
}

/// The `[tools]` table: what this session's jailed tool shells may
/// reach, and what they carry in their environment.
///
/// Constructor invariants (guaranteed by `parse_tools`, owed by any
/// direct construction): every `env` name and every `set` key is
/// non-empty and appears exactly once across both lists; neither names
/// `PATH`, `HOME` or `TMPDIR`, which the server owns
/// (`client/serve.session_environment`); `set` is sorted by name, since
/// the TOML dict loses file order and everything derived from a
/// catalogue must be deterministic; every `path` entry is a non-empty
/// absolute directory, listed once, in file order.
pub type ToolsConfig {
  ToolsConfig(
    /// Whether jailed tool shells get network egress.
    network: ToolNetwork,
    /// Host environment variable *names*, passed through to every jailed
    /// tool shell. The values are read from the server's own environment
    /// at boot and never live in this file, the same discipline
    /// `api_key_env` follows.
    env: List(String),
    /// Literal `name = "value"` pairs set in every jailed tool shell,
    /// sorted by name.
    set: List(#(String, String)),
    /// Directories appended to the jailed shell's `PATH`, after the
    /// server's own entries, in file order. The server owns the front of
    /// `PATH` so the shell resolves the same `gleam` and `erl` the compiler
    /// does; this is how an operator adds the rest of a host's tools —
    /// `/opt/homebrew/bin` for `gh` on a Homebrew Mac — without taking
    /// that over.
    path: List(String),
    /// Whether the language-server queries are offered as top-level
    /// tools. A model-facing registry choice and not a jail setting; it
    /// sits here because this is the table that decides which tools a
    /// session's operator wants.
    lsp_tools: LspTools,
    /// Built-in tools this file deactivates for the sessions that load it, in
    /// file order, each named once. They add to the names `LOOM_DISABLE_TOOLS`
    /// lists; see `client/serve` for the union. A name this host does not
    /// build is not an error, the same as in the environment variable.
    disabled: List(String),
  )
}

/// A named alternative to the default role table: the same `[roles]` with the
/// roles a `[profiles.<name>.roles]` table names replaced, whole entry for whole
/// entry. A profile in a parsed `Catalog` is already complete, so choosing one
/// is a replacement of `Catalog.roles` and needs no merge at the point of use.
///
/// A profile is also the unit an operator starts a session narrow under and
/// widens deliberately. Beside its roles it may carry a sandbox preset
/// (`ProfileSandbox`), the most tools the session may hold (`tools`) and the
/// grants an approval may carry (`approval_ceiling`). Each is optional, and an
/// absent one leaves the session on the file-level table, exactly as a session
/// with no profile runs. `client/serve` applies them where the session is
/// composed, on every open, so a profile switch widens or narrows the session
/// the next time it is built.
///
/// ## Examples
///
/// ```gleam
/// // catalog.Profile(name: "deepseek", roles: [#(model.Main, ["deepseek"]), ..])
/// ```
///
pub type Profile {
  Profile(
    /// The table key, which satisfies `storage/catalogue.is_profile_name`.
    name: String,
    /// The complete role table this profile routes, in the same canonical
    /// order and with the same invariants as `Catalog.roles`.
    roles: List(#(model.Role, List(String))),
    /// The `[profiles.<name>.sandbox]` table, or `None` when the profile has
    /// none. A key it holds replaces the file-level value of the same name for a
    /// session on this profile.
    sandbox: Option(ProfileSandbox),
    /// The `[profiles.<name>] tools` array: the most tools a session on this
    /// profile may hold active, or `None` for no ceiling. The session starts
    /// with exactly these tools active, and an operator's `active_tools` change
    /// may only narrow the set.
    tools: Option(List(String)),
    /// The `[profiles.<name>.approval_ceiling]` table, or `None` when the
    /// profile has none. An approval of a refused call may then carry only the
    /// grants it admits.
    approval_ceiling: Option(approval_ceiling.Ceiling),
  )
}

/// The sandbox a profile starts its sessions in, from a
/// `[profiles.<name>.sandbox]` table. Every key is optional: one that is present
/// replaces the file-level value of the same name, and one that is absent
/// inherits it. A profile may therefore widen one thing and leave the rest
/// alone, which is what lets an operator start a session narrow and widen it
/// one key at a time.
///
/// ## Examples
///
/// ```gleam
/// // catalog.ProfileSandbox(read_scope: Some(catalog.WorkspaceReads), ..)
/// ```
///
pub type ProfileSandbox {
  ProfileSandbox(
    /// The readable filesystem scope, replacing `[workspace] read_scope`.
    read_scope: Option(ReadScope),
    /// Whether jailed tool shells reach the network, replacing `[tools] network`.
    network: Option(ToolNetwork),
    /// Built-in tools deactivated for the session, added to the deactivations
    /// the file and the environment already name.
    disabled: List(String),
    /// Host regions bound into the session's jails, added to the mounts
    /// `[workspace] mounts` names.
    mounts: List(WorkspaceMount),
  )
}

/// The parsed catalogue: entries plus the role → fallback-chain table,
/// plus any configured MCP and language servers.
///
/// Constructor invariants (guaranteed by `parse`, owed by any direct
/// construction): entry names are unique; every chain is non-empty and
/// names only existing entries; `model.Main` is routed; `models`,
/// `roles`, `mcp_servers` and `lsp_servers` are in the deterministic
/// orders `parse` produces (entries and servers sorted by name, roles in
/// the six-role canonical order); no file extension is claimed by two
/// language servers; profiles are sorted by name, and each one's chains name
/// only existing entries and route `main`.
pub type Catalog {
  Catalog(
    /// The entries, sorted by name.
    models: List(CatalogModel),
    /// Ordered fallback chains, best entry first, per routed role. This is
    /// the role set a session routes by: the default `[roles]` table until
    /// `select_profile` replaces it with a profile's.
    roles: List(#(model.Role, List(String))),
    /// The named alternatives to `roles`, sorted by name; `[]` when
    /// `[profiles]` is absent.
    profiles: List(Profile),
    /// The MCP servers, sorted by name; `[]` when `[mcp]` is absent.
    mcp_servers: List(McpServer),
    /// The language servers, sorted by name; `[]` when `[lsp]` is
    /// absent, which is a workspace that gets no `lsp_*` tools at all.
    lsp_servers: List(LspServer),
  )
}

/// The role an advisor strand is seeded from: a `Custom` role rather than
/// a sixth named one, because `provider/model.Role`'s five names are the
/// design-doc vocabulary and `Custom` is what that type provides for a
/// role an application defines. Routing it is optional — `main` is still
/// the only route a session cannot run without — and a catalogue that
/// omits it simply has no advisor.
///
/// ## Examples
///
/// ```gleam
/// assert catalog.advisor_role == model.Custom("advisor")
/// ```
///
pub const advisor_role = model.Custom("advisor")

/// The role a project's router session routes on (protocol-change/106). It is
/// optional like the advisor: a catalogue that omits it routes on `subagent`
/// and then `main`, in that order, through `harness/routing`.
///
/// ## Examples
///
/// ```gleam
/// assert catalog.router_role == model.Custom("router")
/// ```
///
pub const router_role = model.Custom("router")

// The seven routable roles, in the canonical order listings use. The
// advisor and the router come last because no session needs them, and
// this order is the one an operator reads down.
const routable_roles = [
  model.Main,
  model.Subagent,
  model.Plan,
  model.Summarize,
  model.Vision,
  advisor_role,
  router_role,
]

// --- parsing ---------------------------------------------------------------

/// Parses a `loom.toml` catalogue document. Total: every failure is a
/// human-worded `Error` naming the offending table or key — the message
/// the server prints when it refuses to boot on a bad config.
///
/// ## Examples
///
/// ```gleam
/// // catalog.parse(toml_text)
/// // -> Ok(catalog.Catalog(models: [...], roles: [...]))
/// ```
///
/// ```gleam
/// assert catalog.parse("")
///   == Error("the catalogue needs a [models.<name>] table")
/// ```
///
pub fn parse(text: String) -> Result(Catalog, String) {
  use #(catalogue, _document) <- result.map(parse_with_document(text))
  catalogue
}

/// Validates the whole catalogue and retains its parsed document for the
/// remaining configuration readers. The host selects a profile and model
/// before reading those tables, preserving the existing error precedence.
/// Nothing is cached: every call parses the supplied text again.
///
/// ## Examples
///
/// ```gleam
/// assert catalog.parse_with_document("")
///   == Error("the catalogue needs a [models.<name>] table")
/// ```
@internal
pub fn parse_with_document(
  text: String,
) -> Result(#(Catalog, Dict(String, tom.Toml)), String) {
  use document <- result.try(
    tom.parse(text)
    |> result.map_error(describe_parse_error),
  )

  // Top-level strictness lives here, including over the `[[rule]]` and
  // `[[schedule]]` tables this module never reads (`client/rules` and
  // `client/schedule` own their contents): it has to live in exactly one
  // parser, or a typoed table name would be refused by neither. The
  // converse obligation is the one that bites — a table missing from
  // this list is refused outright however well its own parser
  // understands it, so adding a parser to `serve.load_config` means
  // adding its table name here. `schedule` and `schedules` are two
  // different tables, not a typo for each other: the repeated
  // `[[schedule]]` an operator writes one of per heartbeat, and the
  // singular `[schedules]` policy table saying whether the model may
  // write any of its own. `memory` is `client/memory_config`'s: what
  // each run starts with. `jobs` is `client/jobs`'s: the ceiling a background job's
  // wall is clamped to, which an operator raises for a workspace whose
  // dev server has to outlive the default hour. `secrets` is
  // `client/secrets`'s: how the daemon obtains a named credential from
  // the host at boot, for the names `api_key_env` and `[tools] env`
  // already mention. `retry` is `client/retryconf`'s: the provider retry
  // ladder's attempts and delays, which `serve.load_config` reads beside the
  // other operator tables and which is refused here if this list omits it.
  // `executors` is `client/executors`'s: the peers an orchestrator may place a
  // session's workspace on, read once when the daemon starts. `pools` is
  // `client/pools`': named groups of those executors a session may be placed
  // on without naming one. `workspaces` is `client/workspaces`': the checkouts
  // an executor serves, read the same way. `orchestrators` is
  // `client/orchestrators`': the other orchestrators this daemon asks which of
  // them owns a session it has no record of. `directory` is
  // `client/directory/settings`': the members of the session directory's
  // Khepri cluster, when this daemon is one of them. `spawners` is
  // `client/spawners`': which other orchestrators may start subagents on this
  // one, and on what terms. `project` is `client/project_settings`': the
  // limits and finishing keys of project mode, read once when the daemon
  // starts. A key missing from this list is refused for every reader of the
  // file, so a file that set `[project]` was rejected before the table was
  // ever read. `executor_link` and `executor_listener` are
  // `client/untrusted_config`'s: the two ends of the link to an untrusted
  // executor (protocol-change/109). `insights` is `client/insights_settings`':
  // whether the daemon is in development mode for the Insights feed
  // (protocol-change/135). `tool_feed` is `client/tool_feed_settings`': who
  // reads the record of every tool call (protocol-change/164).
  use Nil <- result.try(known_keys(
    dict.keys(document),
    [
      "models", "roles", "mcp", "rule", "schedule", "schedules", "memory",
      "tools", "jobs", "secrets", "workspace", "advisor", "daemon", "lsp",
      "profiles", "peers", "retry", "persistent", "distribution", "executors",
      "pools", "workspaces", "orchestrators", "directory", "spawners", "project",
      "jev", "insights", "tool_feed", "executor_link", "executor_listener",
    ],
    "the top level",
  ))
  use Nil <- result.try(validate_daemon(document))
  use Nil <- result.try(validate_peers(document))
  use Nil <- result.try(validate_distribution(document))
  use Nil <- result.try(validate_executors(document))
  use Nil <- result.try(validate_untrusted(document))
  use Nil <- result.try(validate_pools(document))
  use Nil <- result.try(validate_workspaces(document))
  use Nil <- result.try(validate_orchestrators(document))
  use Nil <- result.try(validate_directory(document))
  use Nil <- result.try(validate_spawners(document))
  use model_tables <- result.try(
    table_entries(document, "models")
    |> result.replace_error("the catalogue needs a [models.<name>] table"),
  )
  use role_table <- result.try(
    table_entries(document, "roles")
    |> result.replace_error(
      "the catalogue needs a [roles] table routing at least main",
    ),
  )
  use models <- result.try(parse_models(model_tables))
  use roles <- result.try(parse_roles(role_table, models))
  use profiles <- result.try(parse_profiles(document, models, roles))
  use mcp_servers <- result.try(parse_mcp_servers(document))
  use lsp_servers <- result.try(parse_lsp_servers(document))
  Ok(#(
    Catalog(models:, roles:, profiles:, mcp_servers:, lsp_servers:),
    document,
  ))
}

// Startup and session loading validate the same daemon table. Only the
// startup owner consumes its limits; a session cannot reconfigure the daemon.
fn validate_daemon(document: Dict(String, tom.Toml)) -> Result(Nil, String) {
  daemon_limits.from_document(document) |> result.replace(Nil)
}

// `[peers]` is the daemon owner's policy for linking sessions without a
// grant (protocol-change/077). Like `[daemon]` it is read once at startup and
// validated wherever the file is read, so a typo is refused by every parser.
fn validate_peers(document: Dict(String, tom.Toml)) -> Result(Nil, String) {
  peer_defaults.from_document(document) |> result.replace(Nil)
}

// `[distribution]` is the daemon owner's trust setting for Erlang distribution
// (protocol-change/078). Only the daemon starts it, but a typo in a pin or a
// credential path is refused wherever the file is read, as for `[peers]`.
fn validate_distribution(
  document: Dict(String, tom.Toml),
) -> Result(Nil, String) {
  distribution.from_document(document) |> result.replace(Nil)
}

// `[executors.<name>]` names the peers an orchestrator may place workspaces on
// (protocol-change/078). The check needs `[distribution]`, because an executor
// is a pinned peer, so it runs after that table's own validation.
fn validate_executors(document: Dict(String, tom.Toml)) -> Result(Nil, String) {
  executors.from_document(document) |> result.replace(Nil)
}

// `[executor_link]` and `[executor_listener]` are the two ends of the link to
// an untrusted executor (protocol-change/109).
fn validate_untrusted(document: Dict(String, tom.Toml)) -> Result(Nil, String) {
  untrusted_config.from_document(document) |> result.replace(Nil)
}

// `[pools.<name>]` groups executors a session may be placed on without naming
// one (protocol-change/078). Its members are executors, so it runs after the
// executors' own validation.
fn validate_pools(document: Dict(String, tom.Toml)) -> Result(Nil, String) {
  pools.from_document(document) |> result.replace(Nil)
}

// `[workspaces.<name>]` names the checkouts an executor serves
// (protocol-change/078). Like `[executors.<name>]` it needs `[distribution]`.
fn validate_workspaces(
  document: Dict(String, tom.Toml),
) -> Result(Nil, String) {
  workspaces.from_document(document) |> result.replace(Nil)
}

// `[orchestrators.<name>]` names the peers this daemon asks who owns a session
// it does not know (protocol-change/078). Like `[executors.<name>]` it needs
// `[distribution]`, because an orchestrator is a pinned peer.
fn validate_orchestrators(
  document: Dict(String, tom.Toml),
) -> Result(Nil, String) {
  orchestrators.from_document(document) |> result.replace(Nil)
}

// `[directory]` makes this daemon a member of the session directory's Khepri
// cluster (protocol-change/083). Its members are pinned peers and every listed
// orchestrator must be one, so it runs after both of those tables' checks.
fn validate_directory(document: Dict(String, tom.Toml)) -> Result(Nil, String) {
  directory_settings.from_document(document) |> result.replace(Nil)
}

// `[spawners.<name>]` says which orchestrators may start subagents here
// (protocol-change/084). Its nodes are pinned peers and its placements are
// executors and pools, so it runs after the validation of all of them.
fn validate_spawners(document: Dict(String, tom.Toml)) -> Result(Nil, String) {
  spawners.from_document(document) |> result.replace(Nil)
}

// tom renders a TOML parse failure as a structured value; the server
// prints strings, so both variants are worded here.

/// Renders a TOML parse failure into a human-readable diagnostic error string.
/// Renders a TOML parse failure into a human-readable diagnostic error string.
fn describe_parse_error(error: tom.ParseError) -> String {
  case error {
    tom.Unexpected(got:, expected:) ->
      "not valid toml: expected " <> expected <> ", got `" <> got <> "`"
    tom.KeyAlreadyInUse(key:) ->
      "not valid toml: the key " <> string.join(key, ".") <> " appears twice"
  }
}

// Reads a top-level table's entries. `[models.x]` headers and inline
// `models = {x = ...}` tables are both TOML; accept either shape.

/// Reads a top-level table's entries from either header tables or inline tables.
fn table_entries(
  document: Dict(String, tom.Toml),
  key: String,
) -> Result(List(#(String, tom.Toml)), Nil) {
  case dict.get(document, key) {
    // Extract mcp table from document if present.
    // Extract profiles table from document if present.
    // Extract set table from tools table.
    Ok(tom.Table(entries)) | Ok(tom.InlineTable(entries)) ->
      Ok(dict.to_list(entries))
    _ -> Error(Nil)
  }
}

// Every model entry, sorted by name so the catalogue (and everything
// derived from it — the gateway registry, the `models` listing) is
// deterministic regardless of file order, which the TOML dict loses.

/// Parses all model configuration tables sorted deterministically by model name.
fn parse_models(
  tables: List(#(String, tom.Toml)),
) -> Result(List(CatalogModel), String) {
  // Decide how tables affects parse_models before continuing catalogue parsing.
  use Nil <- result.try(case tables {
    // Verify that the models table contains at least one entry.
    [] -> Error("the [models] table is empty; define [models.<name>] entries")
    _ -> Ok(Nil)
  })

  tables
  |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
  |> list.try_map(fn(entry) { parse_model(entry.0, entry.1) })
}

/// Parses a single model configuration table into a CatalogModel.
fn parse_model(name: String, value: tom.Toml) -> Result(CatalogModel, String) {
  let place = "models." <> name

  // Decide how value affects parse_model before continuing catalogue parsing.
  use fields <- result.try(case value {
    // Extract fields dictionary from TOML table.
    // Extract fields from MCP server table.
    // Extract profile table fields.
    tom.Table(fields) | tom.InlineTable(fields) -> Ok(fields)
    _ -> Error(place <> " must be a table")
  })

  // Refuse unknown keys instead of ignoring them: a typoed
  // `api_key_env` silently ignored would dispatch with the wrong key
  // name and fail confusingly at the first request. `headers` gets its
  // own message because it could smuggle a credential into any adapter.

  // Decide how dict.has_key(fields, "headers") affects parse_model before continuing catalogue parsing.
  use Nil <- result.try(case dict.has_key(fields, "headers") {
    // Disallow api_key_env for codex subscription.
    // Disallow reserving default profile name.
    // Refuse unknown keys instead of ignoring them: a typoed
    // Refuse unsupported per-model headers.
    True ->
      Error(
        place
        <> ": per-model headers are not supported; credentials belong to"
        <> " the selected provider's authentication boundary",
      )
    False -> Ok(Nil)
  })

  use Nil <- result.try(known_keys(
    dict.keys(fields),
    [
      "dialect", "base_url", "api_key_env", "model_id", "context_window",
      "max_output_tokens", "thinking", "pricing", "vision", "max_images", "auth",
      "profile", "cyber_access", "service_tier", "command",
    ],
    place,
  ))
  use dialect_text <- result.try(required_string(fields, place, "dialect"))

  // Decide how dialect_text affects parse_model before continuing catalogue parsing.
  use Nil <- result.try(reject_stray_command(fields, place, dialect_text))

  // Decide how dialect_text affects parse_model before continuing catalogue parsing.
  use dialect <- result.try(case dialect_text {
    // Parse dialect identifier string.
    "anthropic" -> Ok(Anthropic)
    "openai" -> Ok(OpenAiCompatible)
    "openai-responses" -> Ok(OpenAiResponses)
    "gemini" -> Ok(Gemini)
    "codex-subscription" ->
      parse_subscription_profile(fields, place)
      |> result.map(fn(profile) { CodexSubscription(profile:) })
    "claude-agent" ->
      mcp_command(fields, place)
      |> result.map(fn(command) { ClaudeAgent(command:) })
    other ->
      Error(
        place
        <> ".dialect must be \"anthropic\", \"openai\", \"gemini\", \"openai-responses\", \"codex-subscription\" or \"claude-agent\", got \""
        <> other
        <> "\"",
      )
  })

  use Nil <- result.try(validate_auth(fields, place, dialect))
  use cyber_access <- result.try(parse_cyber_access(fields, place, dialect))
  use service_tier <- result.try(parse_service_tier(fields, place, dialect))

  // Configure base endpoint address and authentication environment keys.

  // Decide how dialect affects parse_model before continuing catalogue parsing.
  use base_url <- result.try(case dialect {
    // Configure authentication environment variable.
    // Configure base endpoint address.
    CodexSubscription(profile: _) | ClaudeAgent(command: _) -> Ok("")
    Anthropic | OpenAiCompatible | OpenAiResponses | Gemini ->
      case optional_string(fields, place, "base_url") {
        Ok(Ok(url)) -> Ok(strip_trailing_slash(url))
        Ok(Error(Nil)) -> Ok(default_base_url(dialect))
        Error(message) -> Error(message)
      }
  })

  // Decide how dialect affects parse_model before continuing catalogue parsing.
  use api_key_env <- result.try(case dialect {
    CodexSubscription(profile: _) -> Ok("")
    Anthropic
    | OpenAiCompatible
    | OpenAiResponses
    | ClaudeAgent(command: _)
    | Gemini -> required_string(fields, place, "api_key_env")
  })

  // Parse model identity, token context bounds, and thinking options.
  use model_id <- result.try(required_string(fields, place, "model_id"))
  use context_window <- result.try(positive_int(fields, place, "context_window"))
  use max_output_tokens <- result.try(positive_int(
    fields,
    place,
    "max_output_tokens",
  ))

  // Decide how optional_string(fields, place, "thinking") affects parse_model before continuing catalogue parsing.
  use thinking <- result.try(case optional_string(fields, place, "thinking") {
    // Parse model thinking level configuration.
    Ok(Ok(level)) -> parse_thinking(place, level, model_id, dialect)
    Ok(Error(Nil)) -> Ok(model.ThinkingOff)
    Error(message) -> Error(message)
  })

  use pricing <- result.try(parse_pricing(fields, place))

  // Explicit endpoint declarations win. Otherwise use the known model's
  // capability, so older catalogues route GLM image turns without requiring
  // a newly introduced flag. Unknown identities retain legacy behavior.

  // Decide how dict.get(fields, "vision") affects parse_model before continuing catalogue parsing.
  use vision <- result.try(case dict.get(fields, "vision") {
    Ok(tom.Bool(True)) -> Ok(ReadsImages)
    Ok(tom.Bool(False)) -> Ok(TextOnly)
    Ok(_other) -> Error(place <> ".vision must be true or false")
    Error(Nil) -> Ok(default_image_reading(model_id))
  })

  // Decide how dict.has_key(fields, "max_images") affects parse_model before continuing catalogue parsing.
  use max_images <- result.try(case dict.has_key(fields, "max_images") {
    // Parse maximum image limit per turn.
    True -> positive_int(fields, place, "max_images")
    False -> Ok(image_budget.default_max_images)
  })

  Ok(CatalogModel(
    name:,
    dialect:,
    base_url:,
    api_key_env:,
    model_id:,
    context_window:,
    max_output_tokens:,
    thinking:,
    pricing:,
    vision:,
    max_images:,
    cyber_access:,
    service_tier:,
  ))
}

/// Parses optional cyber_access for Responses dialects and refuses unsupported dialects.
/// An entry labelled for another adapter must not silently pass this selection
/// through as ordinary request policy.
fn parse_cyber_access(
  fields: Dict(String, tom.Toml),
  place: String,
  dialect: Dialect,
) -> Result(Option(model.CyberAccessProgram), String) {
  use selection <- result.try(optional_string(fields, place, "cyber_access"))

  // Check if cyber_access field is specified.

  // Check if service_tier field is specified.
  case selection {
    Error(Nil) -> Ok(None)
    Ok(value) -> {
      // Decide how dialect affects parse_cyber_access before continuing catalogue parsing.
      use Nil <- result.try(case dialect {
        // Validate dialect supports cyber_access.
        // Validate dialect supports service_tier.
        OpenAiResponses | CodexSubscription(profile: _) -> Ok(Nil)
        Anthropic | OpenAiCompatible | ClaudeAgent(command: _) | Gemini ->
          Error(
            place <> ".cyber_access is only supported for Responses dialects",
          )
      })

      // Parse cyber access program name.

      // Parse service tier identifier.

      // Check client_id string format constraints.
      case value {
        "standard" -> Ok(Some(model.StandardCyberAccess))
        "daybreak_blue" -> Ok(Some(model.DaybreakBlue))
        "daybreak_red" -> Ok(Some(model.DaybreakRed))
        other ->
          Error(
            place
            <> ".cyber_access must be standard, daybreak_blue or daybreak_red, got "
            <> other,
          )
      }
    }
  }
}

// A serving tier is meaningful only on Responses endpoints. Invalid selections
// fail during catalogue loading rather than silently changing request policy.

/// Parses service_tier configuration for Responses endpoints.
fn parse_service_tier(
  fields: Dict(String, tom.Toml),
  place: String,
  dialect: Dialect,
) -> Result(Option(model.ResponsesServiceTier), String) {
  use selection <- result.try(optional_string(fields, place, "service_tier"))

  // Decide how selection affects parse_service_tier before continuing catalogue parsing.
  case selection {
    Error(Nil) -> Ok(None)
    Ok(value) -> {
      // Decide how dialect affects parse_service_tier before continuing catalogue parsing.
      use Nil <- result.try(case dialect {
        OpenAiResponses | CodexSubscription(profile: _) -> Ok(Nil)
        Anthropic | OpenAiCompatible | ClaudeAgent(command: _) | Gemini ->
          Error(
            place <> ".service_tier is only supported for Responses dialects",
          )
      })

      // Decide how value affects parse_service_tier before continuing catalogue parsing.
      case value {
        "default" -> Ok(Some(model.DefaultServiceTier))
        "fast" -> Ok(Some(model.FastServiceTier))
        other ->
          Error(place <> ".service_tier must be default or fast, got " <> other)
      }
    }
  }
}

// Match complete model identities, never a family prefix: GLM-5.3-Flash
// supports images while GLM-5.3 does not. An explicit `vision` declaration
// remains authoritative for endpoints with different capabilities.
fn default_image_reading(model_id: String) -> ImageReading {
  case string.lowercase(model_id) {
    "zai-org/glm-5.3" | "glm-5.3" -> TextOnly
    _ -> ReadsImages
  }
}

// The optional `[models.<name>.pricing]` table. Absent means unpriced, and
// an unpriced model records the zero cost it always has — annotating no
// model is a supported configuration, not a degraded one.
//
// `input` and `output` are required once the table exists, because a rate
// card that prices neither of the two buckets every response fills is a
// typo rather than a choice. The two cache rates default to `input`: the
// cached buckets are prompt tokens either way, so charging them at the
// prompt rate can only over-report, and an operator who notices a total
// that is too high goes and writes the real discount down. Defaulting them
// to zero would do the opposite and quietly under-report spend, which is
// the failure an operator cannot see.

// The optional `[models.<name>.pricing]` table. Absent means unpriced, and
// an unpriced model records the zero cost it always has — annotating no
// model is a supported configuration, not a degraded one.
//
// `input` and `output` are required once the table exists, because a rate
// card that prices neither of the two buckets every response fills is a
// typo rather than a choice. The two cache rates default to `input`: the
// cached buckets are prompt tokens either way, so charging them at the
// prompt rate can only over-report, and an operator who notices a total
// that is too high goes and writes the real discount down. Defaulting them
// to zero would do the opposite and quietly under-report spend, which is
// the failure an operator cannot see.
/// Parses pricing configuration table for token rate calculations.
fn parse_pricing(
  fields: Dict(String, tom.Toml),
  place: String,
) -> Result(Option(pricing.Pricing), String) {
  // Decide how dict.get(fields, "pricing") affects parse_pricing before continuing catalogue parsing.
  use table <- result.try(case dict.get(fields, "pricing") {
    // Extract pricing table if present.
    Ok(tom.Table(rates)) | Ok(tom.InlineTable(rates)) -> Ok(Some(rates))
    Ok(_other) -> Error(place <> ".pricing must be a table")
    Error(Nil) -> Ok(None)
  })

  // Parse individual token pricing rates.
  case table {
    None -> Ok(None)
    Some(rates) -> {
      let place = place <> ".pricing"
      use Nil <- result.try(known_keys(
        dict.keys(rates),
        ["input", "output", "cache_read", "cache_write"],
        place,
      ))
      use input <- result.try(required_rate(rates, place, "input"))
      use output <- result.try(required_rate(rates, place, "output"))
      use cache_read <- result.try(optional_rate(
        rates,
        place,
        "cache_read",
        input,
      ))
      use cache_write <- result.try(optional_rate(
        rates,
        place,
        "cache_write",
        input,
      ))
      Ok(Some(pricing.Pricing(input:, output:, cache_read:, cache_write:)))
    }
  }
}

// A rate is a dollar amount per million tokens. TOML distinguishes `3` from
// `3.0` and an operator writing a whole-dollar rate will write the former,
// so both are accepted; anything else, and any negative amount, names the
// model and the key it came from.

// A rate is a dollar amount per million tokens. TOML distinguishes `3` from
// `3.0` and an operator writing a whole-dollar rate will write the former,
// so both are accepted; anything else, and any negative amount, names the
// model and the key it came from.
/// Parses a numeric token rate from a float or integer value.
fn rate_of(
  value: tom.Toml,
  place: String,
  key: String,
) -> Result(Float, String) {
  // Extract numeric rate from float or int TOML value.

  // Decide how value affects rate_of before continuing catalogue parsing.
  let amount = case value {
    tom.Float(rate) -> Ok(rate)
    tom.Int(rate) -> Ok(int.to_float(rate))
    _other ->
      Error(
        place
        <> "."
        <> key
        <> " must be a number of US dollars per million tokens",
      )
  }

  use amount <- result.try(amount)

  // Verify rate is not negative.
  case amount <. 0.0 {
    True ->
      Error(
        place
        <> "."
        <> key
        <> " must not be negative, got "
        <> float.to_string(amount),
      )
    False -> Ok(amount)
  }
}

/// Parses a required token pricing rate.
fn required_rate(
  rates: Dict(String, tom.Toml),
  place: String,
  key: String,
) -> Result(Float, String) {
  case dict.get(rates, key) {
    Ok(value) -> rate_of(value, place, key)
    Error(Nil) -> Error(place <> "." <> key <> " is required")
  }
}

/// Parses an optional token pricing rate with default fallback.
fn optional_rate(
  rates: Dict(String, tom.Toml),
  place: String,
  key: String,
  fallback: Float,
) -> Result(Float, String) {
  case dict.get(rates, key) {
    Ok(value) -> rate_of(value, place, key)
    Error(Nil) -> Ok(fallback)
  }
}

// Authentication is closed at loading: a subscription entry carries only
// a native login profile, while API-key entries carry only a secret name.

// Authentication is closed at loading: a subscription entry carries only
// a native login profile, while API-key entries carry only a secret name.
/// Validates authentication configuration consistency with model dialect.
fn validate_auth(
  fields: Dict(String, tom.Toml),
  place: String,
  dialect: Dialect,
) -> Result(Nil, String) {
  // Check authentication requirements per dialect.
  case dialect {
    CodexSubscription(profile: _) -> validate_subscription_auth(fields, place)
    OpenAiResponses -> {
      use Nil <- result.try(reject_api_key_profile(fields, place))
      use auth <- result.try(required_string(fields, place, "auth"))

      // Verify auth mode is api-key.

      // Determine HTTP authentication scheme from auth setting.
      case auth {
        "api-key" -> Ok(Nil)
        _ -> Error(place <> ".auth must be \"api-key\" for openai-responses")
      }
    }
    ClaudeAgent(command: _) -> {
      use Nil <- result.try(reject_api_key_profile(fields, place))

      // The agent program knows its own server, so an address would be a
      // setting that does nothing.
      use Nil <- result.try(case dict.has_key(fields, "base_url") {
        True -> Error(place <> ".base_url is not supported for claude-agent")
        False -> Ok(Nil)
      })

      // The login token is the only way in, so there is nothing to choose.
      case dict.has_key(fields, "auth") {
        True -> Error(place <> ".auth is not supported for claude-agent")
        False -> Ok(Nil)
      }
    }
    Anthropic | OpenAiCompatible | Gemini -> {
      use Nil <- result.try(reject_api_key_profile(fields, place))

      // Ensure auth field is not set for non-responses dialects.
      case dict.has_key(fields, "auth") {
        True -> Error(place <> ".auth is only supported for openai-responses")
        False -> Ok(Nil)
      }
    }
  }
}

// A subscription profile names credentials held outside the catalogue.
// Refuse every field that could redirect those credentials or paste a key.

// A subscription profile names credentials held outside the catalogue.
// Refuse every field that could redirect those credentials or paste a key.
/// Validates subscription authentication parameters.
fn validate_subscription_auth(
  fields: Dict(String, tom.Toml),
  place: String,
) -> Result(Nil, String) {
  use auth <- result.try(required_string(fields, place, "auth"))

  // Decide how auth affects validate_subscription_auth before continuing catalogue parsing.
  use Nil <- result.try(case auth {
    // Check auth mode is codex.
    "codex" -> Ok(Nil)
    _ -> Error(place <> ".auth must be \"codex\" for codex-subscription")
  })

  // Decide how dict.has_key(fields, "api_key_env") affects validate_subscription_auth before continuing catalogue parsing.
  use Nil <- result.try(case dict.has_key(fields, "api_key_env") {
    True ->
      Error(place <> ".api_key_env is not supported for codex-subscription")
    False -> Ok(Nil)
  })

  // Disallow base_url for codex subscription.
  case dict.has_key(fields, "base_url") {
    True -> Error(place <> ".base_url is not supported for codex-subscription")
    False -> Ok(Nil)
  }
}

// An API-key entry cannot silently adopt a subscription profile.

/// Rejects profile field on API-key model entries.
fn reject_api_key_profile(
  fields: Dict(String, tom.Toml),
  place: String,
) -> Result(Nil, String) {
  case dict.has_key(fields, "profile") {
    True -> Error(place <> ".profile is not supported for API-key providers")
    False -> Ok(Nil)
  }
}

/// Refuses a program on an entry that would never start it.
fn reject_stray_command(
  fields: Dict(String, tom.Toml),
  place: String,
  dialect: String,
) -> Result(Nil, String) {
  case dialect, dict.has_key(fields, "command") {
    "claude-agent", _ | _, False -> Ok(Nil)
    _, True -> Error(place <> ".command is only supported for claude-agent")
  }
}

// Native login accepts one portable profile-name grammar. Check
// it here so a loaded catalogue cannot fail later on a path-like name.

// Native login accepts one portable profile-name grammar. Check
// it here so a loaded catalogue cannot fail later on a path-like name.
/// Parses subscription profile name and checks syntax validity.
fn parse_subscription_profile(
  fields: Dict(String, tom.Toml),
  place: String,
) -> Result(String, String) {
  use profile <- result.try(required_string(fields, place, "profile"))

  // Check profile string matches valid subscription profile pattern.
  case valid_subscription_profile(profile) {
    True -> Ok(profile)
    False ->
      Error(
        place
        <> ".profile must be 1-64 ASCII letters, digits, underscores or hyphens, starting with a letter or digit",
      )
  }
}

/// Validates characters and length of subscription profile identifier.
fn valid_subscription_profile(profile: String) -> Bool {
  let alphanumeric =
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"

  // Every permitted character is one byte, so a longer profile is refused
  // before any of its graphemes are walked.
  use <- bool.guard(when: string.byte_size(profile) > 64, return: False)

  // Validate all graphemes are within alphanumeric and punctuation set.
  case string.to_graphemes(profile) {
    [] -> False
    [first, ..rest] ->
      string.contains(alphanumeric, first)
      && list.all(rest, fn(part) { string.contains(alphanumeric <> "_-", part) })
  }
}

/// The dialect's conventional endpoint root, used when an entry names
/// none. Baseten-style entries always set their own `base_url`.
///
/// ## Examples
///
/// ```gleam
/// assert catalog.default_base_url(catalog.OpenAiCompatible)
///   == "https://api.openai.com/v1"
/// ```
///
pub fn default_base_url(dialect: Dialect) -> String {
  case dialect {
    Anthropic -> "https://api.anthropic.com"
    OpenAiCompatible -> "https://api.openai.com/v1"
    OpenAiResponses -> "https://api.openai.com/v1"
    CodexSubscription(profile: _) | ClaudeAgent(command: _) -> ""
    Gemini -> "https://generativelanguage.googleapis.com/v1beta"
  }
}

// The provider gateway's ProviderConfig invariant is "no trailing
// slash"; normalize here so config authors need not care.
fn strip_trailing_slash(url: String) -> String {
  case string.ends_with(url, "/") {
    True -> strip_trailing_slash(string.drop_end(url, 1))
    False -> url
  }
}

// "unsupported" is the config author's word for "this model has no
// reasoning mode"; it maps to off, which sends no thinking field at
// all — exactly what such an endpoint needs to receive.

// "unsupported" is the config author's word for "this model has no
// reasoning mode"; it maps to off, which sends no thinking field at
// all — exactly what such an endpoint needs to receive.
/// Parses model thinking level identifier.
fn parse_thinking(
  place: String,
  level: String,
  model_id: String,
  dialect: Dialect,
) -> Result(model.ThinkingLevel, String) {
  case level {
    "off" | "unsupported" -> Ok(model.ThinkingOff)
    "low" -> Ok(model.ThinkingLow)
    "medium" -> Ok(model.ThinkingMedium)
    "high" -> Ok(model.ThinkingHigh)
    "xhigh" -> Ok(model.ThinkingXHigh)
    "max" -> Ok(model.ThinkingMax)
    "persistent" ->
      case model.supports_persistent(model_id, dialect_to_string(dialect)) {
        True -> Ok(model.ThinkingPersistent)
        False ->
          Error(
            place
            <> ".thinking = persistent requires a supported Responses model",
          )
      }
    other ->
      Error(
        place
        <> ".thinking must be off, low, medium, high, xhigh, max, persistent, or unsupported, got \""
        <> other
        <> "\"",
      )
  }
}

// The optional [mcp] table: absent parses to no servers, present it
// must be a table of [mcp.<name>] entries. Sorted by name for the same
// reason models are — the TOML dict loses file order, and everything
// derived from the catalogue must be deterministic. Duplicate names
// cannot reach here: tom refuses a repeated `[mcp.<name>]` header as
// KeyAlreadyInUse before this parser runs.

// The optional [mcp] table: absent parses to no servers, present it
// must be a table of [mcp.<name>] entries. Sorted by name for the same
// reason models are — the TOML dict loses file order, and everything
// derived from the catalogue must be deterministic. Duplicate names
// cannot reach here: tom refuses a repeated `[mcp.<name>]` header as
// KeyAlreadyInUse before this parser runs.
/// Parses optional [mcp] table into a list of configured MCP servers.
fn parse_mcp_servers(
  document: Dict(String, tom.Toml),
) -> Result(List(McpServer), String) {
  // Decide how dict.get(document, "mcp") affects parse_mcp_servers before continuing catalogue parsing.
  use tables <- result.try(case dict.get(document, "mcp") {
    Ok(tom.Table(entries)) | Ok(tom.InlineTable(entries)) ->
      Ok(dict.to_list(entries))
    Ok(_other) -> Error("mcp must be a table of [mcp.<name>] entries")
    Error(Nil) -> Ok([])
  })

  tables
  |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
  |> list.try_map(fn(entry) { parse_mcp_server(entry.0, entry.1) })
}

/// Parses one [mcp.<name>] server configuration table.
fn parse_mcp_server(
  name: String,
  value: tom.Toml,
) -> Result(McpServer, String) {
  let place = "mcp." <> name
  use Nil <- result.try(mcp_server_name(name))

  // Decide how value affects parse_mcp_server before continuing catalogue parsing.
  use fields <- result.try(case value {
    tom.Table(fields) | tom.InlineTable(fields) -> Ok(fields)
    _ -> Error(place <> " must be a table")
  })

  // Same strictness as models: a typoed `api_key_env` silently ignored
  // would spawn the server with no key and fail confusingly at its
  // first request.
  use Nil <- result.try(known_keys(
    dict.keys(fields),
    ["command", "url", "auth", "api_key_env", "client_id", "runs_on"],
    place,
  ))
  use target <- result.try(mcp_target(fields, place))

  // Decide how optional_string(fields, place, "runs_on") affects parse_mcp_server before continuing catalogue parsing.
  use runs_on <- result.try(case optional_string(fields, place, "runs_on") {
    // Parse host runner location for MCP server.
    Ok(Error(Nil)) | Ok(Ok("orchestrator")) -> Ok(RunsOnOrchestrator)
    Ok(Ok("executor")) -> Ok(RunsOnExecutor)
    Ok(Ok(_other)) ->
      Error(place <> ".runs_on must be \"orchestrator\" or \"executor\"")
    Error(message) -> Error(message)
  })

  Ok(McpServer(name:, target:, runs_on:))
}

/// Determines whether MCP server target is stdio command or remote HTTP.
fn mcp_target(
  fields: Dict(String, tom.Toml),
  place: String,
) -> Result(McpTarget, String) {
  use api_key_env <- result.try(mcp_optional_nonempty(
    fields,
    place,
    "api_key_env",
  ))
  use auth <- result.try(mcp_optional_nonempty(fields, place, "auth"))
  use client_id <- result.try(mcp_client_id(fields, place))

  // Check command and url fields to select transport kind.
  case dict.has_key(fields, "command"), dict.has_key(fields, "url") {
    True, True -> Error(place <> " cannot set both command and url")
    False, False ->
      Error(
        place
        <> ".command is required (or "
        <> place
        <> ".url for a remote HTTP server)",
      )
    True, False -> {
      use command <- result.try(mcp_command(fields, place))

      // Decide how auth affects mcp_target before continuing catalogue parsing.
      use Nil <- result.try(case auth {
        // Verify auth is absent for stdio servers.
        // Verify client_id is absent for stdio servers.
        // Validate optional port number.
        None -> Ok(Nil)
        Some(_) ->
          Error(
            place
            <> ".auth is only supported for remote HTTP servers ("
            <> place
            <> ".url)",
          )
      })

      // Decide how client_id affects mcp_target before continuing catalogue parsing.
      use Nil <- result.try(case client_id {
        None -> Ok(Nil)
        Some(_) ->
          Error(
            place
            <> ".client_id is only supported when "
            <> place
            <> ".auth is \"oauth\"",
          )
      })

      Ok(McpStdio(command:, api_key_env:))
    }
    False, True -> {
      use #(url, scheme, host) <- result.try(mcp_url(fields, place))
      use http_auth <- result.try(mcp_http_auth(
        place,
        scheme,
        host,
        auth,
        api_key_env,
        client_id,
      ))
      Ok(McpHttp(url:, auth: http_auth))
    }
  }
}

/// Reads an optional string field, checking that it is not empty if set.
fn mcp_optional_nonempty(
  fields: Dict(String, tom.Toml),
  place: String,
  key: String,
) -> Result(Option(String), String) {
  case optional_string(fields, place, key) {
    Ok(Ok("")) -> Error(place <> "." <> key <> " must be non-empty")
    Ok(Ok(value)) -> Ok(Some(value))
    Ok(Error(Nil)) -> Ok(None)
    Error(message) -> Error(message)
  }
}

/// Reads and validates optional client ID for MCP OAuth authentication.
fn mcp_client_id(
  fields: Dict(String, tom.Toml),
  place: String,
) -> Result(Option(String), String) {
  use value <- result.try(mcp_optional_nonempty(fields, place, "client_id"))

  // Decide how value affects mcp_client_id before continuing catalogue parsing.
  case value {
    None -> Ok(None)
    Some(id) ->
      // Validate client_id byte length and forbidden control characters.

      // Check path syntax and forbidden characters.
      case
        string.byte_size(id) <= 256
        && !string.contains(id, "\n")
        && !string.contains(id, "\r")
      {
        // Match URL components for acceptable HTTP/HTTPS scheme and host.
        // Parse go module mirror path.
        True -> Ok(Some(id))
        False ->
          Error(
            place
            <> ".client_id must be at most 256 bytes without control characters",
          )
      }
  }
}

/// Parses and validates remote MCP server URL.
fn mcp_url(
  fields: Dict(String, tom.Toml),
  place: String,
) -> Result(#(String, String, String), String) {
  // Decide how dict.get(fields, "url") affects mcp_url before continuing catalogue parsing.
  use raw <- result.try(case dict.get(fields, "url") {
    // Extract url string from server fields.
    Ok(tom.String("")) -> Error(place <> ".url must be non-empty")
    Ok(tom.String(text)) -> Ok(text)
    Ok(_other) -> Error(place <> ".url must be a string")
    Error(Nil) -> Error(place <> ".url is required")
  })

  let invalid =
    place
    <> ".url must be an absolute http:// or https:// URL without userinfo or fragment"
  use parsed <- result.try(uri.parse(raw) |> result.replace_error(invalid))

  // Decide how the validation result affects mcp_url before continuing catalogue parsing.
  use #(scheme, host) <- result.try(
    case parsed.scheme, parsed.host, parsed.userinfo, parsed.fragment {
      Some("https"), Some(host), None, None if host != "" -> Ok(#("https", host))
      Some("http"), Some(host), None, None if host != "" -> Ok(#("http", host))
      _, _, _, _ -> Error(invalid)
    },
  )

  // Decide how parsed.port determines mcp_url validation.
  use Nil <- result.try(case parsed.port {
    None -> Ok(Nil)
    Some(port) if port > 0 && port <= 65_535 -> Ok(Nil)
    Some(_) -> Error(place <> ".url has an invalid port")
  })

  Ok(#(raw, scheme, host))
}

/// Validates HTTP authentication settings for a remote MCP server.
fn mcp_http_auth(
  place: String,
  scheme: String,
  host: String,
  auth: Option(String),
  api_key_env: Option(String),
  client_id: Option(String),
) -> Result(McpHttpAuth, String) {
  let no_client_id = fn() {
    // Verify client_id is not set.
    case client_id {
      None -> Ok(Nil)
      Some(_) ->
        Error(
          place
          <> ".client_id is only supported when "
          <> place
          <> ".auth is \"oauth\"",
        )
    }
  }

  // Decide how auth determines mcp_http_auth validation.
  case auth {
    None -> {
      use Nil <- result.try(no_client_id())

      // Disallow api_key_env when auth is none.

      // Disallow api_key_env when auth is oauth.

      // Require api_key_env when auth is bearer.

      // Require api_key_env when auth is macaroon.

      // Select auth type based on api_key_env.
      case api_key_env {
        None -> Ok(McpNoAuth)
        Some(env_name) -> Ok(McpBearerAuth(api_key_env: env_name))
      }
    }
    Some("none") -> {
      use Nil <- result.try(no_client_id())

      // Decide how api_key_env determines mcp_http_auth validation.
      case api_key_env {
        None -> Ok(McpNoAuth)
        Some(_) ->
          Error(
            place
            <> ".api_key_env is not supported when "
            <> place
            <> ".auth is \"none\"",
          )
      }
    }
    Some("bearer") -> {
      use Nil <- result.try(no_client_id())

      // Decide how api_key_env determines mcp_http_auth validation.
      case api_key_env {
        Some(env_name) -> Ok(McpBearerAuth(api_key_env: env_name))
        None ->
          Error(
            place
            <> ".api_key_env is required when "
            <> place
            <> ".auth is \"bearer\"",
          )
      }
    }
    Some("macaroon") -> {
      use Nil <- result.try(no_client_id())

      // Decide how api_key_env determines mcp_http_auth validation.
      case api_key_env {
        Some(env_name) -> Ok(McpMacaroonAuth(api_key_env: env_name))
        None ->
          Error(
            place
            <> ".api_key_env is required when "
            <> place
            <> ".auth is \"macaroon\"",
          )
      }
    }
    Some("oauth") ->
      case api_key_env {
        Some(_) ->
          Error(
            place
            <> ".api_key_env is not supported when "
            <> place
            <> ".auth is \"oauth\"",
          )
        None ->
          // Ensure OAuth endpoint uses HTTPS or loopback.
          case scheme == "https" || is_loopback_host(host) {
            True -> Ok(McpOAuth(client_id:))
            False ->
              Error(
                place
                <> ".url must use https:// (or loopback http://) when "
                <> place
                <> ".auth is \"oauth\"",
              )
          }
      }
    Some(_other) ->
      Error(
        place <> ".auth must be \"none\", \"bearer\", \"macaroon\" or \"oauth\"",
      )
  }
}

fn is_loopback_host(host: String) -> Bool {
  case string.lowercase(host) {
    "127.0.0.1" | "localhost" | "::1" | "[::1]" -> True
    _other -> False
  }
}

// The table key becomes the `cap/mcp/<name>` module a code-mode program
// imports, so it must be one legal lowercase-ASCII identifier segment —
// judged by the same grammar gate the vetting policy holds every import
// to (`vet_policy.is_legal_module_name`), with the slash excluded here
// because a server name is exactly one segment. "internal" is refused
// by name: `cap/internal/*` is the unimportable marshaling layer, and a
// `cap/mcp/internal` would sit confusingly beside it.

// The table key becomes the `cap/mcp/<name>` module a code-mode program
// imports, so it must be one legal lowercase-ASCII identifier segment —
// judged by the same grammar gate the vetting policy holds every import
// to (`vet_policy.is_legal_module_name`), with the slash excluded here
// because a server name is exactly one segment. "internal" is refused
// by name: `cap/internal/*` is the unimportable marshaling layer, and a
// `cap/mcp/internal` would sit confusingly beside it.
/// Validates that an MCP server name conforms to single-segment module identifier rules.
fn mcp_server_name(name: String) -> Result(Nil, String) {
  let legal =
    !string.contains(name, "/") && vet_policy.is_legal_module_name(name)

  // Check reserved names and legal module identifier format.
  case name, legal {
    "internal", _ ->
      Error(
        "mcp.internal is reserved: cap/internal/* is the capability"
        <> " marshaling layer, and a cap/mcp/internal module would sit"
        <> " confusingly beside it; pick another server name",
      )
    _, True -> mcp_name_survives_mangling(name)
    _, False ->
      Error(
        "mcp."
        <> name
        <> " is not a legal server name: the key becomes the cap/mcp/<name>"
        <> " module code-mode programs import, so it must be a single"
        <> " lowercase-ASCII identifier segment ([a-z][a-z0-9_]*)",
      )
  }
}

// The generator's name mangler digests any name it has to change, so a
// key it would change becomes cap/mcp/<name>_<8hex> — not the
// cap/mcp/<name> this module's doc promises. Refusing every
// mangle-altered shape keeps that contract provable: on every
// config-legal name, mangling is the identity. The shapes are
// `client/lsp/profile.mangling_fault`'s, so an `[mcp.<name>]` key and an
// `[lsp.<name>]` key meet one grammar.

// The generator's name mangler digests any name it has to change, so a
// key it would change becomes cap/mcp/<name>_<8hex> — not the
// cap/mcp/<name> this module's doc promises. Refusing every
// mangle-altered shape keeps that contract provable: on every
// config-legal name, mangling is the identity. The shapes are
// `client/lsp/profile.mangling_fault`'s, so an `[mcp.<name>]` key and an
// `[lsp.<name>]` key meet one grammar.
/// Checks that an MCP server name does not change when mangled.
fn mcp_name_survives_mangling(name: String) -> Result(Nil, String) {
  use what <- or_mangled(profile.mangling_fault(name))
  Error(
    "mcp."
    <> name
    <> " "
    <> what
    <> ", which module-name mangling would rewrite — the key must name"
    <> " the cap/mcp/<name> module unchanged",
  )
}

// A clean name passes as `Ok(Nil)`; a fault is handed to the caller,
// which words the refusal for its own table.

// A clean name passes as `Ok(Nil)`; a fault is handed to the caller,
// which words the refusal for its own table.
/// Helper handling mangling fault error dispatch.
fn or_mangled(
  fault: Result(Nil, String),
  refuse: fn(String) -> Result(Nil, String),
) -> Result(Nil, String) {
  case fault {
    Ok(Nil) -> Ok(Nil)
    Error(what) -> refuse(what)
  }
}

// The server's argv: a TOML array of non-empty strings, executable
// first, so at least one element.

// The server's argv: a TOML array of non-empty strings, executable
// first, so at least one element.
/// Parses command argv array for stdio MCP server.
fn mcp_command(
  fields: Dict(String, tom.Toml),
  place: String,
) -> Result(List(String), String) {
  // Decide how dict.get(fields, "command") determines mcp_command validation.
  use items <- result.try(case dict.get(fields, "command") {
    // Extract command array from server table.
    // Extract env array from tools table.
    // Extract mounts array from fields.
    // Extract path array from tools table.
    Ok(tom.Array(items)) -> Ok(items)
    Ok(_other) ->
      Error(place <> ".command must be an array of strings (the argv)")
    Error(Nil) -> Error(place <> ".command is required")
  })

  use argv <- result.try(
    list.try_map(items, fn(item) {
      // Match table structure of workspace mount entry.
      case item {
        tom.String("") ->
          Error(place <> ".command elements must be non-empty strings")
        tom.String(text) -> Ok(text)
        _other ->
          Error(place <> ".command must be an array of strings (the argv)")
      }
    }),
  )

  // Verify command argv contains at least an executable.
  case argv {
    [] -> Error(place <> ".command must name at least the executable")
    _some -> Ok(argv)
  }
}

// --- the [lsp.<name>] tables -----------------------------------------------

/// Parses only the `[lsp.<name>]` tables of a configuration text.
///
/// An executor has no model catalogue, so it cannot call `parse`, which
/// insists on `[models]` and `[roles]`. It still serves language servers for
/// the workspaces it hosts, and this reads the same tables through the same
/// decoder, so a server means the same thing wherever the file is read.
///
/// ## Examples
///
/// ```gleam
/// assert catalog.parse_lsp("") == Ok([])
/// ```
pub fn parse_lsp(text: String) -> Result(List(LspServer), String) {
  use document <- result.try(
    tom.parse(text)
    |> result.map_error(describe_parse_error),
  )
  parse_lsp_servers(document)
}

/// Parses only the `[mcp.<name>]` tables of a configuration, with the same
/// rules `parse` applies to them.
///
/// An executor has no model catalogue, so it cannot use `parse`, and it runs
/// the MCP servers its orchestrators expect from its own tables: the command a
/// server runs as names an executable on this machine, and the key variable is
/// read from this machine's environment and secrets. `runs_on` is read and
/// means nothing here, since a server in this file can only run here.
///
/// ## Examples
///
/// ```gleam
/// assert catalog.parse_mcp("") == Ok([])
/// ```
pub fn parse_mcp(text: String) -> Result(List(McpServer), String) {
  use document <- result.try(
    tom.parse(text)
    |> result.map_error(describe_parse_error),
  )
  parse_mcp_servers(document)
}

// The optional [lsp] table: absent parses to no servers, which is the
// workspace that registers no `lsp_*` tools and pays nothing. Present, it
// must be a table of [lsp.<name>] tables, and they are decoded by
// `client/lsp/profile`, the one decoder an extension manifest's profiles
// will go through as well, so the two can never accept different things
// (ADR-016 §1).

// The optional [lsp] table: absent parses to no servers, which is the
// workspace that registers no `lsp_*` tools and pays nothing. Present, it
// must be a table of [lsp.<name>] tables, and they are decoded by
// `client/lsp/profile`, the one decoder an extension manifest's profiles
// will go through as well, so the two can never accept different things
// (ADR-016 §1).
/// Parses optional [lsp] table into language server configurations.
fn parse_lsp_servers(
  document: Dict(String, tom.Toml),
) -> Result(List(LspServer), String) {
  case dict.get(document, "lsp") {
    Ok(tom.Table(entries)) | Ok(tom.InlineTable(entries)) ->
      profile.decode_servers(entries)
    Ok(_other) -> Error("lsp must be a table of [lsp.<name>] entries")
    Error(Nil) -> Ok([])
  }
}

// The role table: every key must be a routable role name, every value a
// non-empty array of defined entry names, and main must be routed —
// the harness cannot run a strand without a main identity.

// The role table: every key must be a routable role name, every value a
// non-empty array of defined entry names, and main must be routed —
// the harness cannot run a strand without a main identity.
/// Parses roles table and checks that main role is configured.
fn parse_roles(
  entries: List(#(String, tom.Toml)),
  models: List(CatalogModel),
) -> Result(List(#(model.Role, List(String))), String) {
  use routed <- result.try(parse_role_table("roles", entries, models))
  let roles = in_canonical_order(routed)

  // Ensure main role is routed in role table.
  case list.key_find(roles, model.Main) {
    Ok(_chain) -> Ok(roles)
    Error(Nil) -> Error("the [roles] table must route main")
  }
}

// Checks each row of a role table and resolves it against the defined
// entries, without deciding which roles must be present: `[roles]` must route
// main, while a profile's table names only the roles it replaces. `place` is
// the table's path in the file, so a refusal names `profiles.fast.roles.main`
// and not an ambiguous `roles.main`.

// Checks each row of a role table and resolves it against the defined
// entries, without deciding which roles must be present: `[roles]` must route
// main, while a profile's table names only the roles it replaces. `place` is
// the table's path in the file, so a refusal names `profiles.fast.roles.main`
// and not an ambiguous `roles.main`.
/// Parses a role table mapping role names to fallback chains.
fn parse_role_table(
  place: String,
  entries: List(#(String, tom.Toml)),
  models: List(CatalogModel),
) -> Result(List(#(model.Role, List(String))), String) {
  list.try_map(entries, fn(entry) {
    let #(role_name, value) = entry
    use role <- result.try(parse_role(place, role_name))
    use chain <- result.try(parse_chain(
      place <> "." <> role_name,
      value,
      models,
    ))

    // A vision chain is the operator's contract that every entry in
    // it reads images; an entry declaring `vision = false` in that
    // chain would let a retryable failure walk an image straight to a
    // model that cannot read it, silently — the one outcome the
    // `vision` key exists to make impossible. Refuse it at parse,
    // role and entry named, the same strictness a typoed model name
    // gets.
    use Nil <- result.try(case role {
      model.Vision -> vision_chain_all_read(place, chain, models)
      _ -> Ok(Nil)
    })

    Ok(#(role, chain))
  })
}

// Canonical role order, independent of TOML dict order, so listings and
// snapshots are deterministic.

// Canonical role order, independent of TOML dict order, so listings and
// snapshots are deterministic.
/// Sorts routed roles into canonical order.
fn in_canonical_order(
  routed: List(#(model.Role, List(String))),
) -> List(#(model.Role, List(String))) {
  list.filter_map(routable_roles, fn(role) {
    list.key_find(routed, role)
    |> result.map(fn(chain) { #(role, chain) })
  })
}

// The `[profiles]` table: each key a profile name, each value a table whose
// only key is `roles`. A profile is validated here, at load, against the same
// entries as `[roles]`, so a typoed model or role name in a profile nobody has
// selected yet still refuses the file instead of failing the first session
// that picks it. Its roles are laid over `defaults` so the result is complete.

// The `[profiles]` table: each key a profile name, each value a table whose
// only key is `roles`. A profile is validated here, at load, against the same
// entries as `[roles]`, so a typoed model or role name in a profile nobody has
// selected yet still refuses the file instead of failing the first session
// that picks it. Its roles are laid over `defaults` so the result is complete.
/// Parses profiles table into a list of Profile configurations.
fn parse_profiles(
  document: Dict(String, tom.Toml),
  models: List(CatalogModel),
  defaults: List(#(model.Role, List(String))),
) -> Result(List(Profile), String) {
  // Decide how dict.get(document, "profiles") determines parse_profiles validation.
  use tables <- result.try(case dict.get(document, "profiles") {
    Ok(tom.Table(entries)) | Ok(tom.InlineTable(entries)) ->
      Ok(dict.to_list(entries))
    Ok(_other) ->
      Error("profiles must be a table of [profiles.<name>.roles] entries")
    Error(Nil) -> Ok([])
  })

  tables
  |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
  |> list.try_map(fn(entry) {
    parse_profile(entry.0, entry.1, models, defaults)
  })
}

/// Parses an individual profile configuration and applies role overrides.
fn parse_profile(
  name: String,
  value: tom.Toml,
  models: List(CatalogModel),
  defaults: List(#(model.Role, List(String))),
) -> Result(Profile, String) {
  let place = "profiles." <> name

  // Decide how stored_catalogue.is_profile_name(name) determines parse_profile validation.
  use Nil <- result.try(case stored_catalogue.is_profile_name(name) {
    // Validate profile name characters.
    True -> Ok(Nil)
    False ->
      Error(
        place
        <> " is not a profile name (lowercase letters, numbers, `_` and `-`,"
        <> " starting with a letter, at most "
        <> int.to_string(stored_catalogue.profile_name_limit)
        <> " characters)",
      )
  })

  // Decide how name == default_profile determines parse_profile validation.
  use Nil <- result.try(case name == default_profile {
    True ->
      Error(
        place
        <> " is reserved: `"
        <> default_profile
        <> "` names the default [roles] in `/profile "
        <> default_profile
        <> "`, so a table of that name could never be chosen there",
      )
    False -> Ok(Nil)
  })

  // Decide how value determines parse_profile validation.
  use fields <- result.try(case value {
    tom.Table(fields) | tom.InlineTable(fields) -> Ok(fields)
    _ -> Error(place <> " must be a table")
  })

  use Nil <- result.try(known_keys(
    dict.keys(fields),
    ["roles", "sandbox", "tools", "approval_ceiling"],
    place,
  ))

  use sandbox <- result.try(profile_sandbox(place, fields))
  use ceiling <- result.try(profile_ceiling(place, fields))
  use tools <- result.try(profile_tools(place, fields))

  // A tool the profile both holds and deactivates is a contradiction the
  // session could not open cleanly: the ceiling seeds the strand with a tool
  // the sandbox then refuses. The file is a trust decision, so it is refused
  // here, naming both keys and the tool.
  use Nil <- result.try(disjoint_tools(place, tools, sandbox))

  // Parse role assignments declared under the profile's roles table.
  use entries <- result.try(case dict.get(fields, "roles") {
    Ok(tom.Table(entries)) | Ok(tom.InlineTable(entries)) ->
      Ok(dict.to_list(entries))
    _ -> Error(place <> " needs a [" <> place <> ".roles] table")
  })

  // Decide how entries determines parse_profile validation.
  use Nil <- result.try(case entries {
    // Ensure profile declares at least one role.
    [] -> Error(place <> ".roles must name at least one role")
    _ -> Ok(Nil)
  })

  use replaced <- result.try(parse_role_table(
    place <> ".roles",
    entries,
    models,
  ))
  Ok(Profile(
    name:,
    roles: override_roles(defaults, replaced),
    sandbox:,
    tools:,
    approval_ceiling: ceiling,
  ))
}

/// The profile's optional `[profiles.<name>.sandbox]` table, or `None` when the
/// profile has no `sandbox` key. `read_scope` and `network` reuse the two-word
/// decoders the file-level tables use, so a profile cannot spell a scope or a
/// network posture the rest of the file could not; `mounts` reuses the
/// `[workspace] mounts` entry decoder, and a path named there and in
/// `[workspace] mounts` is refused at session open, where both lists are in
/// hand (`client/serve`). The profile's own `mounts` may not repeat a path.
///
/// ## Examples
///
/// ```gleam
/// // catalog.profile_sandbox("profiles.narrow", dict.new())
/// // -> Ok(option.None)
/// ```
fn profile_sandbox(
  profile: String,
  fields: Dict(String, tom.Toml),
) -> Result(Option(ProfileSandbox), String) {
  let place = profile <> ".sandbox"

  // An absent key is the ordinary profile: nothing of the file is replaced.
  use table <- result.try(case dict.get(fields, "sandbox") {
    Error(Nil) -> Ok(None)
    Ok(tom.Table(fields)) | Ok(tom.InlineTable(fields)) -> Ok(Some(fields))
    Ok(_) -> Error(place <> " must be a table")
  })

  // An absent table inherits the file's values; a present one is decoded.
  case table {
    None -> Ok(None)
    Some(fields) -> {
      // Every key the sandbox accepts is listed here, and the configuration
      // reference is checked against this list.
      use Nil <- result.try(known_keys(
        dict.keys(fields),
        [
          "read_scope",
          "network",
          "allow",
          "deny",
          "disabled",
          "mounts",
        ],
        place,
      ))
      use read_scope <- result.try(profile_scope(place, fields))
      use network <- result.try(profile_network(place, fields))
      use disabled <- result.try(disabled_names(place, fields))
      use mounts <- result.try(profile_mounts(place, fields))
      Ok(Some(ProfileSandbox(read_scope:, network:, disabled:, mounts:)))
    }
  }
}

/// The profile's `read_scope`, absent when the key is.
fn profile_scope(
  place: String,
  fields: Dict(String, tom.Toml),
) -> Result(Option(ReadScope), String) {
  case optional_string(fields, place, "read_scope") {
    Ok(Ok(word)) -> parse_read_scope(word) |> result.map(Some)
    Ok(Error(Nil)) -> Ok(None)
    Error(reason) -> Error(reason)
  }
}

/// The profile's `network`, absent when the key is. The vocabulary is the
/// `[tools]` table's, proxy included, and so are its host lists: `allow` and
/// `deny` are read beside `network = "proxy"` from the same table, so a
/// profile may name a narrower egress than the file's instead of only a
/// posture. An `allow` or `deny` naming hosts beside `full` or `off` is
/// refused, as it is in `[tools]`.
fn profile_network(
  place: String,
  fields: Dict(String, tom.Toml),
) -> Result(Option(ToolNetwork), String) {
  // Absent means the profile names no posture, and no host list either.
  case optional_string(fields, place, "network") {
    Ok(Ok(word)) -> {
      use posture <- result.try(parse_tool_network(word))
      network_lists(fields, place, posture) |> result.map(Some)
    }
    Ok(Error(Nil)) -> {
      // A host list with no posture beside it is the same mistake `[tools]`
      // refuses: nothing would read it. What a list is waiting for is a
      // posture, so its refusal names the key and the word it needs.
      let stray = case
        list.find(["allow", "deny"], fn(key) { dict.has_key(fields, key) })
      {
        Error(Nil) -> Ok(None)
        Ok(key) ->
          Error(place <> "." <> key <> " is only read with network = \"proxy\"")
      }

      use _ <- result.try(stray)
      Ok(None)
    }
    Error(reason) -> Error(reason)
  }
}

/// The profile's `mounts`, added to the `[workspace] mounts` entries at session
/// open. An array or an array of tables, as `[workspace] mounts` accepts both.
fn profile_mounts(
  place: String,
  fields: Dict(String, tom.Toml),
) -> Result(List(WorkspaceMount), String) {
  let shape =
    place
    <> ".mounts must be an array of { path = \"/abs\", access = \"ro\"|\"rw\" } tables"

  // An array, or an array of tables; anything else is not a mount list.
  use items <- result.try(case dict.get(fields, "mounts") {
    Error(Nil) -> Ok([])
    Ok(tom.Array(items)) -> Ok(items)

    // `[[profiles.<name>.sandbox.mounts]]` states the same list one table
    // per entry, and arrives already split into tables.
    Ok(tom.ArrayOfTables(tables)) -> Ok(list.map(tables, tom.InlineTable))
    Ok(_) -> Error(shape)
  })

  use mounts <- result.try(
    list.try_map(items, fn(item) {
      workspace_mount(item) |> result.map_error(fn(_) { shape })
    }),
  )

  // One path bound twice has two answers to whether it may be written.
  list.try_fold(mounts, [], fn(seen, mount) {
    case list.contains(seen, mount.path) {
      True ->
        Error(place <> ".mounts names " <> mount.path <> " more than once")
      False -> Ok([mount.path, ..seen])
    }
  })
  |> result.replace(mounts)
}

/// The profile's optional `[profiles.<name>.approval_ceiling]` table, read by the
/// one decoder every ceiling has (`approval_ceiling.from_table`), so a profile
/// and a spawner cannot come to accept different keys. `None` when the profile
/// has no `approval_ceiling` key, which is a session with no ceiling.
fn profile_ceiling(
  profile: String,
  fields: Dict(String, tom.Toml),
) -> Result(Option(approval_ceiling.Ceiling), String) {
  let place = profile <> ".approval_ceiling"

  // An absent key is a profile with no ceiling; a present one is a table
  // the shared ceiling decoder reads, and anything else is refused.
  case dict.get(fields, "approval_ceiling") {
    Error(Nil) -> Ok(None)
    Ok(tom.Table(table)) | Ok(tom.InlineTable(table)) ->
      approval_ceiling.from_table(table, place) |> result.map(Some)
    Ok(_) -> Error(place <> " must be a table")
  }
}

/// The profile's optional `tools` array: the ceiling on the session's active
/// tools. A name must be non-empty and free of whitespace and control
/// characters, the same shape the comma list `LOOM_DISABLE_TOOLS` reads, and
/// each may appear once. Whether the host builds a tool of that name is asked
/// at session open, against the registry, because the catalogue is parsed
/// before anything is registered.
fn profile_tools(
  profile: String,
  fields: Dict(String, tom.Toml),
) -> Result(Option(List(String)), String) {
  let place = profile <> ".tools"

  // An absent key is a profile with no ceiling; a present one is an array
  // of tool names, and anything else is refused.
  case dict.get(fields, "tools") {
    Error(Nil) -> Ok(None)
    Ok(tom.Array(_)) ->
      name_array(place, fields, "tools")
      |> result.try(unique_names(_, place))
    Ok(_) -> Error(place <> " must be an array of tool names")
  }
}

/// Refuses a profile whose `tools` ceiling names a tool its own `sandbox`
/// disabled. A profile with either key absent has nothing to contradict.
fn disjoint_tools(
  profile: String,
  tools: Option(List(String)),
  sandbox: Option(ProfileSandbox),
) -> Result(Nil, String) {
  case tools, sandbox {
    Some(tools), Some(ProfileSandbox(disabled:, ..)) ->
      case list.find(disabled, fn(name) { list.contains(tools, name) }) {
        Ok(name) ->
          Error(
            profile
            <> " names \""
            <> name
            <> "\" in both .tools and .sandbox.disabled: a deactivated tool"
            <> " cannot be one the profile holds active",
          )
        Error(Nil) -> Ok(Nil)
      }
    _, _ -> Ok(Nil)
  }
}

/// Refuses a name repeated in a profile's tool ceiling or deactivation list: two
/// lines naming one tool is a file the operator meant to edit, not a list to
/// quietly shorten.
fn unique_names(
  names: List(String),
  place: String,
) -> Result(Option(List(String)), String) {
  list.fold(names, Ok([]), fn(seen, name) {
    use seen <- result.try(seen)

    // A name already written is a repeat; the first occurrence stays.
    case list.contains(seen, name) {
      True -> Error(place <> " names " <> name <> " more than once")
      False -> Ok([name, ..seen])
    }
  })
  |> result.map(fn(seen) { Some(list.reverse(seen)) })
}

/// The built-in tools a table deactivates: an array of non-empty tool names
/// with no whitespace in them, each named once. A tool name is an identifier the
/// registry answers to, so a name with a space in it can name nothing. Whether
/// this host builds a tool of that name is not asked here: the catalogue is
/// parsed before anything registers, and `LOOM_DISABLE_TOOLS` already allows a
/// name this host does not build.
fn disabled_names(
  place: String,
  fields: Dict(String, tom.Toml),
) -> Result(List(String), String) {
  use names <- result.try(name_array(place <> ".disabled", fields, "disabled"))
  use named <- result.try(unique_names(names, place <> ".disabled"))
  Ok(option.unwrap(named, []))
}

// Whether a name holds an ASCII whitespace or control character, or a
// space anywhere: the characters a tool name is an identifier without.
fn control_inside(name: String) -> Bool {
  list.any(string.to_utf_codepoints(name), fn(point) {
    let code = string.utf_codepoint_to_int(point)
    code == 0x20 || code < 0x21 || code == 0x7f
  })
}

/// An array of tool names under `key`, each non-empty and free of whitespace
/// and control characters. `label` is the key's full name, for the messages,
/// because a name with a space in it is a typo an operator needs to find.
fn name_array(
  label: String,
  fields: Dict(String, tom.Toml),
  key: String,
) -> Result(List(String), String) {
  let words = label <> " must be an array of tool names"

  // An absent key names no tools; an array of strings is read; the rest is not.
  use items <- result.try(case dict.get(fields, key) {
    Error(Nil) -> Ok([])
    Ok(tom.Array(items)) -> Ok(items)
    Ok(_) -> Error(words)
  })

  list.try_map(items, fn(item) {
    // Only a non-empty string free of ASCII whitespace and control
    // characters is a tool name. `trim` strips the ends only, so a tab or a
    // newline inside a name is asked of every character.
    case item {
      tom.String(name) if name != "" ->
        case string.trim(name) == name && !control_inside(name) {
          True -> Ok(name)
          False ->
            Error(
              label <> " holds \"" <> name <> "\", which is not a tool name",
            )
        }
      _ -> Error(words)
    }
  })
}

// The default role set with `replaced` laid over it: a role the profile names
// takes the profile's whole chain, and a role it omits keeps the default's.
// `key_find` takes the first match, so the replacements go first. The result
// is in canonical order, so it compares and lists like `[roles]`.
fn override_roles(
  defaults: List(#(model.Role, List(String))),
  replaced: List(#(model.Role, List(String))),
) -> List(#(model.Role, List(String))) {
  in_canonical_order(list.append(replaced, defaults))
}

/// Parses a role name string into a Role enum variant.
fn parse_role(place: String, name: String) -> Result(model.Role, String) {
  // Match role name keyword.
  case name {
    "main" -> Ok(model.Main)
    "subagent" -> Ok(model.Subagent)
    "plan" -> Ok(model.Plan)
    "summarize" -> Ok(model.Summarize)
    "vision" -> Ok(model.Vision)
    "advisor" -> Ok(advisor_role)
    "router" -> Ok(router_role)
    other ->
      Error(
        place
        <> "."
        <> other
        <> " is not a routable role (main, subagent, plan, summarize,"
        <> " vision, advisor, router)",
      )
  }
}

/// Parses a fallback chain array of model names.
fn parse_chain(
  place: String,
  value: tom.Toml,
  models: List(CatalogModel),
) -> Result(List(String), String) {
  // Decide how value determines parse_chain validation.
  use names <- result.try(case value {
    // Extract model names array from TOML value.
    tom.Array(items) ->
      list.try_map(items, fn(item) {
        case item {
          tom.String(name) -> Ok(name)
          _ -> Error(place <> " entries must be model names (strings)")
        }
      })
    _ -> Error(place <> " must be an array of model names, best first")
  })

  // Decide how names determines parse_chain validation.
  use Nil <- result.try(case names {
    // Ensure chain contains at least one model name.
    [] -> Error(place <> " must name at least one model")
    _ -> Ok(Nil)
  })

  list.try_each(names, fn(name) {
    case list.find(models, fn(entry) { entry.name == name }) {
      Ok(_entry) -> Ok(Nil)
      Error(Nil) ->
        Error(place <> " names \"" <> name <> "\", which is not in [models]")
    }
  })
  |> result.map(fn(_nil) { names })
}

// The vision chain's own strictness: every entry it names declares
// `vision = true`. Reached only for the `vision` role, where a
// text-only entry would let a retryable failure walk an image to a
// model that cannot read it — the silent drop the key exists to
// refuse. The entry exists by the time this runs; `parse_chain`
// already rejected unknown names.

// The vision chain's own strictness: every entry it names declares
// `vision = true`. Reached only for the `vision` role, where a
// text-only entry would let a retryable failure walk an image to a
// model that cannot read it — the silent drop the key exists to
// refuse. The entry exists by the time this runs; `parse_chain`
// already rejected unknown names.
/// Verifies that all models in a vision role chain declare image reading support.
fn vision_chain_all_read(
  place: String,
  chain: List(String),
  models: List(CatalogModel),
) -> Result(Nil, String) {
  list.try_each(chain, fn(name) {
    case list.find(models, fn(entry) { entry.name == name }) {
      Ok(CatalogModel(vision: TextOnly, ..)) ->
        Error(
          place
          <> ".vision names \""
          <> name
          <> "\", which declares vision = false; a vision chain must list"
          <> " only entries that read images",
        )
      _ -> Ok(Nil)
    }
  })
}

// Shared strictness helper: the present keys must all be known ones.

/// Validates that a dictionary contains only known allowed keys.
fn known_keys(
  present: List(String),
  allowed: List(String),
  place: String,
) -> Result(Nil, String) {
  case list.find(present, fn(key) { !list.contains(allowed, key) }) {
    Error(Nil) -> Ok(Nil)
    Ok(unknown) ->
      Error(
        "unknown key `"
        <> unknown
        <> "` in "
        <> place
        <> " (allowed: "
        <> string.join(allowed, ", ")
        <> ")",
      )
  }
}

/// Reads a required non-empty string field from a TOML table.
fn required_string(
  fields: Dict(String, tom.Toml),
  place: String,
  key: String,
) -> Result(String, String) {
  case dict.get(fields, key) {
    Ok(tom.String(text)) if text != "" -> Ok(text)
    Ok(tom.String(_empty)) -> Error(place <> "." <> key <> " must be non-empty")
    Ok(_other) -> Error(place <> "." <> key <> " must be a string")
    Error(Nil) -> Error(place <> "." <> key <> " is required")
  }
}

// Ok(Ok(text)) present, Ok(Error(Nil)) absent, Error(message) mistyped.

/// Reads an optional string field from a TOML table.
fn optional_string(
  fields: Dict(String, tom.Toml),
  place: String,
  key: String,
) -> Result(Result(String, Nil), String) {
  case dict.get(fields, key) {
    Ok(tom.String(text)) -> Ok(Ok(text))
    Ok(_other) -> Error(place <> "." <> key <> " must be a string")
    Error(Nil) -> Ok(Error(Nil))
  }
}

/// Reads a positive integer field from a TOML table.
fn positive_int(
  fields: Dict(String, tom.Toml),
  place: String,
  key: String,
) -> Result(Int, String) {
  case dict.get(fields, key) {
    Ok(tom.Int(value)) if value > 0 -> Ok(value)
    Ok(tom.Int(value)) ->
      Error(
        place <> "." <> key <> " must be positive, got " <> int.to_string(value),
      )
    Ok(_other) -> Error(place <> "." <> key <> " must be an integer")
    Error(Nil) -> Error(place <> "." <> key <> " is required")
  }
}

// --- the [tools] table -----------------------------------------------------

/// The default development posture permits ordinary network access without
/// inheriting secret environment values. `network = "off"` narrows egress.
///
/// ## Examples
///
/// ```gleam
/// assert catalog.default_tools().network == catalog.ToolNetworkFull
/// ```
///
pub fn default_tools() -> ToolsConfig {
  ToolsConfig(
    network: ToolNetworkFull,
    env: [],
    set: [],
    path: [],
    lsp_tools: LspToolsOff,
    disabled: [],
  )
}

/// One `[workspace] mounts` entry: a host region an operator states the
/// session's jails may reach, and whether they may write it.
///
/// This is the escape hatch of `protocol-change/020`, not the default
/// path. The regions an ordinary build needs are derived — the toolchain
/// from discovery, the sibling checkouts from `gleam.toml` path
/// dependencies, the per-user caches from a fixed well-known set — and
/// only what no manifest describes is written here.
pub type WorkspaceMount {
  WorkspaceMount(
    /// The absolute host path to bind.
    path: String,
    /// Read-only or read-write, from the entry's `access` word.
    access: MountAccess,
  )
}

/// The readable filesystem scope, independent of workspace write access.
pub type ReadScope {
  /// Installed tools and host files are readable, except protected paths.
  HostReads

  /// Only the workspace, system runtime, and explicit mounts are readable.
  WorkspaceReads
}

/// The `[workspace]` table selects read scope, explicit additional mounts,
/// and how a workspace's private Go caches are bounded and seeded.
pub type WorkspaceConfig {
  WorkspaceConfig(
    /// Host reads by default; workspace reads select a restricted view.
    read_scope: ReadScope,
    /// Additional operator-authorized read-only or writable regions.
    mounts: List(WorkspaceMount),
    /// The size, in MiB, above which a starting session retires the
    /// workspace's Go build cache (`client/gocache`).
    /// `default_go_cache_limit_mib` when the key is omitted.
    go_cache_limit_mib: Int,
    /// The operator's own Go module cache, offered to the jail read-only as
    /// a module proxy. `None` when the key is omitted, and every module is
    /// then downloaded into the private cache.
    go_module_mirror: Option(String),
  )
}

/// The Go build cache size, in MiB, above which a session start retires
/// the cache: 10 GiB. One busy checkout measured twice that, and a cold
/// rebuild of the same checkout takes minutes, so the default bounds the
/// disk cost without making the common case slow.
pub const default_go_cache_limit_mib = 10_240

/// The `[workspace]` table a file that omits it means: no mounts beyond
/// what the harness derives.
///
/// ## Examples
///
/// ```gleam
/// assert catalog.default_workspace().mounts == []
/// ```
///
pub fn default_workspace() -> WorkspaceConfig {
  WorkspaceConfig(
    read_scope: HostReads,
    mounts: [],
    go_cache_limit_mib: default_go_cache_limit_mib,
    go_module_mirror: None,
  )
}

/// Parses the optional `[workspace]` table out of the same `loom.toml`
/// the catalogue comes from.
///
/// ```toml
/// [workspace]
/// mounts = [
///   { path = "/srv/datasets", access = "ro" },
///   { path = "/var/cache/shared", access = "rw" },
/// ]
/// go_cache_limit_mib = 10240
/// go_module_mirror = "/home/me/go/pkg/mod"
/// ```
///
/// `go_cache_limit_mib` and `go_module_mirror` belong to the private Go
/// caches of `client/gocache`. The limit is a positive integer. The mirror
/// is an absolute path made only of characters a `GOPROXY` URL list carries
/// unescaped. Whether it exists, is a module cache, and stays clear of the
/// workspace and every masked path is judged at session boot, where the
/// composed policy is known.
///
/// Strict for the reason `parse_tools` is: every line here widens what a
/// jailed shell can reach, so a relative path, an unrecognised access
/// word, an unknown key and a repeated path are each a worded `Error`
/// the boot halts on rather than a line that silently grants something
/// other than what it says. A path that overlaps a masked region is a
/// refusal too, but it is made later and by `broker/policy.validate`,
/// which is the one place that sees the composed policy and can name
/// both halves of the contradiction.
///
/// ## Examples
///
/// ```gleam
/// assert catalog.parse_workspace("") == Ok(catalog.default_workspace())
/// ```
///
pub fn parse_workspace(text: String) -> Result(WorkspaceConfig, String) {
  use document <- result.try(
    tom.parse(text)
    |> result.map_error(describe_parse_error),
  )
  workspace_from_document(document)
}

/// Reads workspace policy from the catalogue's already parsed document.
/// The standalone `parse_workspace` retains its TOML error wording; both doors use
/// the same table validation and defaults.
///
/// ## Examples
///
/// ```gleam
/// assert catalog.workspace_from_document(dict.new()) == Ok(catalog.default_workspace())
/// ```
@internal
pub fn workspace_from_document(
  document: Dict(String, tom.Toml),
) -> Result(WorkspaceConfig, String) {
  case dict.get(document, "workspace") {
    Error(Nil) -> Ok(default_workspace())
    Ok(tom.Table(fields)) | Ok(tom.InlineTable(fields)) ->
      workspace_table(fields)
    Ok(_other) -> Error("workspace must be a [workspace] table")
  }
}

/// Parses the [workspace] configuration table.
fn workspace_table(
  fields: Dict(String, tom.Toml),
) -> Result(WorkspaceConfig, String) {
  use Nil <- result.try(known_keys(
    dict.keys(fields),
    ["read_scope", "mounts", "go_cache_limit_mib", "go_module_mirror"],
    "[workspace]",
  ))

  // Decide how use go_cache_limit_mib <- result.try( determines workspace_table validation.
  use go_cache_limit_mib <- result.try(
    case dict.has_key(fields, "go_cache_limit_mib") {
      // Parse go cache limit.
      True -> positive_int(fields, "workspace", "go_cache_limit_mib")
      False -> Ok(default_go_cache_limit_mib)
    },
  )

  // Decide how use go_module_mirror <- result.try( determines workspace_table validation.
  use go_module_mirror <- result.try(
    case optional_string(fields, "workspace", "go_module_mirror") {
      Ok(Ok(path)) -> mirror_path(path) |> result.map(Some)
      Ok(Error(Nil)) -> Ok(None)
      Error(reason) -> Error(reason)
    },
  )

  // Decide how use read_scope <- result.try( determines workspace_table validation.
  use read_scope <- result.try(
    case optional_string(fields, "workspace", "read_scope") {
      // Parse filesystem read scope.
      Ok(Ok(word)) -> parse_read_scope(word)
      Ok(Error(Nil)) -> Ok(HostReads)
      Error(reason) -> Error(reason)
    },
  )

  // Decide how dict.get(fields, "mounts") determines workspace_table validation.
  // An array, or an array of tables; anything else is not a mount list.
  use items <- result.try(case dict.get(fields, "mounts") {
    Ok(tom.Array(items)) -> Ok(items)

    // `[[workspace.mounts]]` states the same list one table per entry,
    // which is the form an operator writing more than a line or two
    // reaches for. It arrives already split into tables, so it is
    // rewrapped rather than parsed a second way.
    Ok(tom.ArrayOfTables(tables)) -> Ok(list.map(tables, tom.InlineTable))
    Ok(_other) -> Error(mounts_shape)
    Error(Nil) -> Ok([])
  })

  use mounts <- result.try(list.try_map(items, workspace_mount))

  // A repeated path is two answers to "may this region be written", and
  // `broker/policy.validate` refuses a duplicate mount anyway. Refusing
  // it here names the file the operator would edit.
  use Nil <- result.try(
    list.try_fold(mounts, [], fn(seen, mount) {
      case list.contains(seen, mount.path) {
        True ->
          Error("workspace.mounts names " <> mount.path <> " more than once")
        False -> Ok([mount.path, ..seen])
      }
    })
    |> result.replace(Nil),
  )
  Ok(WorkspaceConfig(
    read_scope:,
    mounts:,
    go_cache_limit_mib:,
    go_module_mirror:,
  ))
}

// The mirror path is spliced into a `GOPROXY` value, a comma and pipe
// separated list of URLs, as `file://<path>/cache/download`. Go parses
// that as a URL, so a path with a separator, a `%`, a `?`, a `#` or a
// space would be read as something other than the directory the operator
// named. Refusing those characters here costs an operator with an unusual
// path a worded error, and avoids writing a URL escaper whose mistakes
// would send Go to a different directory. A trailing slash is dropped so
// the same directory has one spelling, and the root itself is refused: it
// is never a module cache and would make the read-only mount cover the
// whole host.

// The mirror path is spliced into a `GOPROXY` value, a comma and pipe
// separated list of URLs, as `file://<path>/cache/download`. Go parses
// that as a URL, so a path with a separator, a `%`, a `?`, a `#` or a
// space would be read as something other than the directory the operator
// named. Refusing those characters here costs an operator with an unusual
// path a worded error, and avoids writing a URL escaper whose mistakes
// would send Go to a different directory. A trailing slash is dropped so
// the same directory has one spelling, and the root itself is refused: it
// is never a module cache and would make the read-only mount cover the
// whole host.
/// Validates and normalizes Go module mirror directory path.
fn mirror_path(path: String) -> Result(String, String) {
  let place = "[workspace] go_module_mirror"

  // Strip trailing slash from mirror path.
  let trimmed = case string.ends_with(path, "/") {
    True -> string.drop_end(path, 1)
    False -> path
  }

  let dotted =
    list.any(path_segments.split(trimmed), fn(segment) {
      segment == ".." || segment == "."
    })

  // Decide how this value determines mirror_path validation.
  case
    string.starts_with(trimmed, "/"),
    trimmed,
    dotted,
    mirror_path_clean(trimmed)
  {
    False, _, _, _ ->
      Error(place <> " = \"" <> path <> "\" must be an absolute path")
    True, "", _, _ -> Error(place <> " may not be the root directory")
    True, _, True, _ ->
      Error(
        place
        <> " = \""
        <> path
        <> "\" has a . or .. segment; name the directory itself",
      )
    True, _, False, False ->
      Error(
        place
        <> " = \""
        <> path
        <> "\" may use only letters, digits and the characters . _ - + @ ~ /"
        <> " because it becomes part of the GOPROXY URL list",
      )
    True, _, False, True -> Ok(trimmed)
  }
}

fn mirror_path_clean(path: String) -> Bool {
  string.to_graphemes(path)
  |> list.all(fn(grapheme) { string.contains(mirror_path_alphabet, grapheme) })
}

const mirror_path_alphabet =
  "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-+@~/"

/// Decodes the same filesystem scope in configuration and daemon flags.
///
/// ## Examples
///
/// ```gleam
/// assert catalog.parse_read_scope("workspace") == Ok(catalog.WorkspaceReads)
/// ```
@internal
pub fn parse_read_scope(word: String) -> Result(ReadScope, String) {
  // Match mount access mode string.
  case word {
    "host" -> Ok(HostReads)
    "workspace" -> Ok(WorkspaceReads)
    _ -> Error("read_scope must be host or workspace")
  }
}

const mounts_shape =
  "workspace.mounts must be an array of { path = \"/abs\", access = \"ro\"|\"rw\" } tables"

/// Parses one mount table entry in workspace mounts list.
fn workspace_mount(item: tom.Toml) -> Result(WorkspaceMount, String) {
  // Decide how item determines workspace_mount validation.
  case item {
    tom.Table(fields) | tom.InlineTable(fields) -> {
      use Nil <- result.try(known_keys(
        dict.keys(fields),
        ["path", "access"],
        "a workspace.mounts entry",
      ))
      use path <- result.try(required_string(
        fields,
        "a workspace.mounts entry",
        "path",
      ))

      // A mount path is compared by component and never resolved, on
      // either side of the wire, so a relative one would be judged
      // against nothing and bind nothing.
      use Nil <- result.try(case string.starts_with(path, "/") {
        True -> Ok(Nil)
        False -> Error("workspace.mounts path " <> path <> " must be absolute")
      })

      use access <- result.try(required_string(
        fields,
        "a workspace.mounts entry",
        "access",
      ))
      use access <- result.try(parse_mount_access(access))
      Ok(WorkspaceMount(path:, access:))
    }
    _other -> Error(mounts_shape)
  }
}

/// Parses mount access mode string into MountAccess enum.
fn parse_mount_access(word: String) -> Result(MountAccess, String) {
  case word {
    "ro" -> Ok(MountReadOnly)
    "rw" -> Ok(MountReadWrite)
    other ->
      Error(
        "workspace.mounts access must be \"ro\" or \"rw\", got \""
        <> other
        <> "\"",
      )
  }
}

/// Parses the optional `[tools]` table out of the same `loom.toml` the
/// catalogue comes from — the operator's opt-in to network egress and to
/// an environment wider than the three names the server owns.
///
/// This standalone reader retains its worded TOML errors. Session loading
/// calls `tools_from_document` after the catalogue's top-level key check,
/// sharing the parse without changing ownership of the table's validation.
///
/// Total and strict, for the reason the model tables are: a setting that
/// widens what a jailed shell can reach must never be arrived at by a
/// typo, so an unknown key, an unrecognised network word, a non-string
/// value, a duplicate name and a name the server owns are each a worded
/// `Error` the boot halts on.
///
/// ## Examples
///
/// ```gleam
/// assert catalog.parse_tools("") == Ok(catalog.default_tools())
/// ```
///
/// ```gleam
/// // catalog.parse_tools("[tools]\nnetwork = \"full\"\n")
/// // -> Ok(catalog.ToolsConfig(network: catalog.ToolNetworkFull, ..))
/// ```
///
pub fn parse_tools(text: String) -> Result(ToolsConfig, String) {
  use document <- result.try(
    tom.parse(text)
    |> result.map_error(describe_parse_error),
  )
  tools_from_document(document)
}

/// Reads tool policy from the catalogue's already parsed document.
/// The standalone `parse_tools` retains its TOML error wording; both doors use
/// the same table validation and defaults.
///
/// ## Examples
///
/// ```gleam
/// assert catalog.tools_from_document(dict.new()) == Ok(catalog.default_tools())
/// ```
@internal
pub fn tools_from_document(
  document: Dict(String, tom.Toml),
) -> Result(ToolsConfig, String) {
  case dict.get(document, "tools") {
    Error(Nil) -> Ok(default_tools())
    Ok(tom.Table(fields)) | Ok(tom.InlineTable(fields)) -> tools_table(fields)
    Ok(_other) -> Error("tools must be a [tools] table")
  }
}

// `[tools.set]` is a sub-table of `[tools]`, so `set` arrives as an
// ordinary key here and belongs in the allowed list beside the two
// scalars.
/// Parses [tools] configuration table.
fn tools_table(fields: Dict(String, tom.Toml)) -> Result(ToolsConfig, String) {
  use Nil <- result.try(known_keys(
    dict.keys(fields),
    ["network", "env", "set", "path", "lsp_tools", "allow", "deny", "disabled"],
    "[tools]",
  ))
  use disabled <- result.try(disabled_names("[tools]", fields))

  // Decide how optional_string(fields, "tools", "network") determines tools_table validation.
  use posture <- result.try(case optional_string(fields, "tools", "network") {
    // Parse network egress posture.
    Ok(Ok(word)) -> parse_tool_network(word)
    Ok(Error(Nil)) -> Ok(ToolNetworkFull)
    Error(message) -> Error(message)
  })

  // The host lists belong to the proxy posture alone.
  use network <- result.try(tool_network_lists(fields, posture))

  // Absent means the default, off: a registry change is never guessed.
  use lsp_tools <- result.try(
    case optional_string(fields, "tools", "lsp_tools") {
      Ok(Ok(word)) -> parse_lsp_tools(word)
      Ok(Error(Nil)) -> Ok(LspToolsOff)
      Error(message) -> Error(message)
    },
  )

  use env <- result.try(tool_env_names(fields))
  use set <- result.try(tool_set_pairs(fields))
  use path <- result.try(tool_path_entries(fields))

  // The two lists are one namespace: a name in both would be read from
  // the host and then overwritten by the literal, so whichever the
  // operator meant, one of the two lines does nothing.
  use Nil <- result.try(
    list.try_each(set, fn(pair) {
      case list.contains(env, pair.0) {
        False -> Ok(Nil)
        True ->
          Error(
            "tools."
            <> pair.0
            <> " is named by both `env` and [tools.set]; a name can be read"
            <> " from the host or set to a literal, not both",
          )
      }
    }),
  )
  Ok(ToolsConfig(network:, env:, set:, path:, lsp_tools:, disabled:))
}

// Exactly two words, for the reason `network` has two: a typo must not
// turn a registry change on or off by guessing.
/// Decodes the `lsp_tools` word of the `[tools]` table.
fn parse_lsp_tools(word: String) -> Result(LspTools, String) {
  case word {
    "off" -> Ok(LspToolsOff)
    "on" -> Ok(LspToolsOn)
    other ->
      Error(
        "tools.lsp_tools must be \"off\" or \"on\", got \"" <> other <> "\"",
      )
  }
}

// Exactly three words: a typo must not turn egress on or off by
// guessing, and the third is the posture whose host lists the table's
// `allow` and `deny` keys fill in.
/// Decodes the shared configuration and daemon network flag.
///
/// ## Examples
///
/// ```gleam
/// assert catalog.parse_tool_network("off") == Ok(catalog.ToolNetworkOff)
/// assert catalog.parse_tool_network("proxy")
///   == Ok(catalog.ToolNetworkProxy(allow: [], deny: []))
/// ```
@internal
pub fn parse_tool_network(word: String) -> Result(ToolNetwork, String) {
  case word {
    "off" -> Ok(ToolNetworkOff)
    "full" -> Ok(ToolNetworkFull)

    // The word alone names the posture and admits nothing: the host
    // lists come from the configuration file, and a flag carries none.
    "proxy" -> Ok(ToolNetworkProxy(allow: [], deny: []))
    other ->
      Error(
        "tools.network must be \"off\", \"proxy\" or \"full\", got \""
        <> other
        <> "\"",
      )
  }
}

/// The posture a daemon's `--network` flag leaves: its word, over the host
/// lists the configuration file set.
///
/// A flag names a posture and nothing else, so when the file selected
/// `proxy` with host lists and the flag repeats `proxy`, the lists are
/// kept: the flag restates the posture and does not empty the allowlist.
/// A `proxy` flag over any other configured posture yields a proxy that
/// admits nothing, because a flag carries no host lists and the file gave
/// none to this posture: reading `full` or `off` through a `proxy` flag
/// would widen egress to what the flag refused. Any other flag word
/// replaces the posture whole, since the lists are read only with `proxy`.
///
/// ## Examples
///
/// ```gleam
/// let listed = catalog.ToolNetworkProxy(allow: ["example.com"], deny: [])
/// assert catalog.network_under_flag(Some(catalog.ToolNetworkProxy([], [])), listed)
///   == listed
/// assert catalog.network_under_flag(Some(catalog.ToolNetworkProxy([], [])), catalog.ToolNetworkFull)
///   == catalog.ToolNetworkProxy([], [])
/// ```
@internal
pub fn network_under_flag(
  flag: Option(ToolNetwork),
  configured: ToolNetwork,
) -> ToolNetwork {
  let admits_nothing = ToolNetworkProxy(allow: [], deny: [])

  // A `proxy` flag carries no lists, so the configured posture decides
  // whether there are lists to keep.
  case flag, configured {
    None, _ -> configured
    Some(ToolNetworkProxy(allow: [], deny: [])), ToolNetworkProxy(..) ->
      configured
    Some(ToolNetworkProxy(allow: [], deny: [])), _ -> admits_nothing
    Some(other), _ -> other
  }
}

/// Fills a proxy posture with the `[tools]` host lists.
///
/// `allow` and `deny` are read only with `network = "proxy"`. Under any
/// other posture nothing consults them, so a table that names hosts
/// beside `full` or `off` is refused rather than silently ignored.
fn tool_network_lists(
  fields: Dict(String, tom.Toml),
  posture: ToolNetwork,
) -> Result(ToolNetwork, String) {
  network_lists(fields, "tools", posture)
}

/// The host lists a `network` posture carries, read from the table at
/// `place` (`"tools"` for the shell's egress, a profile's `sandbox` table
/// for a profile's). `allow` and `deny` are read only beside
/// `network = "proxy"`; under any other posture they are refused, because a
/// table naming hosts beside `full` or `off` says something nothing reads.
fn network_lists(
  fields: Dict(String, tom.Toml),
  place: String,
  posture: ToolNetwork,
) -> Result(ToolNetwork, String) {
  // The proxy posture takes the lists; any other posture refuses them.
  case posture {
    ToolNetworkProxy(..) -> {
      use allow <- result.try(host_globs(fields, place, "allow"))
      use deny <- result.try(host_globs(fields, place, "deny"))
      Ok(ToolNetworkProxy(allow:, deny:))
    }

    ToolNetworkOff | ToolNetworkFull ->
      case list.find(["allow", "deny"], fn(key) { dict.has_key(fields, key) }) {
        Error(Nil) -> Ok(posture)
        Ok(key) ->
          Error(place <> "." <> key <> " is only read with network = \"proxy\"")
      }
  }
}

/// Reads one host list (`allow` or `deny`) of the table at `place`, empty
/// when the key is absent. `place` is `"tools"` for the shell's egress and a
/// profile's `sandbox` table for a profile's.
fn host_globs(
  fields: Dict(String, tom.Toml),
  place: String,
  key: String,
) -> Result(List(String), String) {
  let place = place <> "." <> key

  // An absent key is an empty list; any other shape is refused.
  use items <- result.try(case dict.get(fields, key) {
    Ok(tom.Array(items)) -> Ok(items)
    Ok(_other) -> Error(place <> " must be an array of host globs")
    Error(Nil) -> Ok([])
  })

  list.try_map(items, fn(item) {
    case item {
      tom.String(glob) ->
        host_glob.normalize(glob)
        |> result.map_error(fn(reason) { place <> " " <> reason })
      _other -> Error(place <> " must be an array of host globs")
    }
  })
}

// The pass-through names, in file order: an array is ordered and the
// environment is built in the order stated, so nothing is sorted here.

// The pass-through names, in file order: an array is ordered and the
// environment is built in the order stated, so nothing is sorted here.
/// Parses list of pass-through environment variable names in tools table.
fn tool_env_names(
  fields: Dict(String, tom.Toml),
) -> Result(List(String), String) {
  // Decide how dict.get(fields, "env") determines tool_env_names validation.
  use items <- result.try(case dict.get(fields, "env") {
    Ok(tom.Array(items)) -> Ok(items)
    Ok(_other) ->
      Error("tools.env must be an array of environment variable names")
    Error(Nil) -> Ok([])
  })

  use names <- result.try(
    list.try_map(items, fn(item) {
      case item {
        tom.String("") -> Error("tools.env names must be non-empty")
        tom.String(name) -> Ok(name)
        _other ->
          Error("tools.env must be an array of environment variable names")
      }
    }),
  )
  use Nil <- result.try(
    list.try_each(names, fn(name) {
      profile.not_server_owned("tools.env", name)
    }),
  )

  // Ensure no duplicate directory paths in tools.path.

  // Ensure no duplicate environment variable names.
  case list.length(list.unique(names)) == list.length(names) {
    True -> Ok(names)
    False -> Error("tools.env names a variable twice")
  }
}

// The literal pairs. Sorted by name for the reason model entries are:
// the TOML dict loses file order, and a boot's constructed environment
// should not depend on which order a dict happened to hand its keys
// back.
// Directories for the tail of `PATH`, in file order because search order
// is the whole meaning of the list. Absolute, because a relative entry
// would resolve against whatever the shell's working directory happened
// to be — the workspace, which the model writes to.

// The literal pairs. Sorted by name for the reason model entries are:
// the TOML dict loses file order, and a boot's constructed environment
// should not depend on which order a dict happened to hand its keys
// back.
// Directories for the tail of `PATH`, in file order because search order
// is the whole meaning of the list. Absolute, because a relative entry
// would resolve against whatever the shell's working directory happened
// to be — the workspace, which the model writes to.
/// Parses PATH directory entries from tools table.
fn tool_path_entries(
  fields: Dict(String, tom.Toml),
) -> Result(List(String), String) {
  // Decide how dict.get(fields, "path") determines tool_path_entries validation.
  use items <- result.try(case dict.get(fields, "path") {
    Ok(tom.Array(items)) -> Ok(items)
    Ok(_other) -> Error("tools.path must be an array of absolute directories")
    Error(Nil) -> Ok([])
  })

  use names <- result.try(
    list.try_map(items, fn(item) {
      case item {
        tom.String(name) ->
          // Check directory is absolute path.
          case string.starts_with(name, "/") {
            True -> Ok(name)
            False ->
              Error(
                "tools.path entries must be absolute directories, got \""
                <> name
                <> "\"",
              )
          }
        _other -> Error("tools.path must be an array of absolute directories")
      }
    }),
  )

  // Decide how list.length(list.unique(names)) == list.length(names) determines tool_path_entries validation.
  case list.length(list.unique(names)) == list.length(names) {
    True -> Ok(names)
    False -> Error("tools.path lists a directory twice")
  }
}

/// Parses literal environment variable key-value pairs from tools table.
fn tool_set_pairs(
  fields: Dict(String, tom.Toml),
) -> Result(List(#(String, String)), String) {
  // Decide how dict.get(fields, "set") determines tool_set_pairs validation.
  use entries <- result.try(case dict.get(fields, "set") {
    Ok(tom.Table(entries)) | Ok(tom.InlineTable(entries)) ->
      Ok(dict.to_list(entries))
    Ok(_other) -> Error("tools.set must be a [tools.set] table")
    Error(Nil) -> Ok([])
  })

  use pairs <- result.try(
    entries
    |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
    |> list.try_map(fn(entry) {
      case entry.0, entry.1 {
        "", _value -> Error("tools.set names must be non-empty")
        name, tom.String(value) -> Ok(#(name, value))
        name, _other -> Error("tools.set." <> name <> " must be a string")
      }
    }),
  )
  use Nil <- result.try(
    list.try_each(pairs, fn(pair) {
      profile.not_server_owned("tools.set", pair.0)
    }),
  )
  Ok(pairs)
}

// --- the [advisor] table ---------------------------------------------------

/// The `[advisor]` table: what the advisor strand may read with, how
/// often the primary's work is offered to it, and how long a delivered
/// block quiets the next one.
///
/// Constructor invariants: `block_cooldown_reviews` is not negative, and
/// `feed_every_steps` is not negative.
///
/// `tools` names built-in tools, and naming `advise` among them changes
/// nothing: the harness registers it for the advisor whatever this says,
/// and `advisor.active_tools` prepends and deduplicates, so the name is
/// accepted rather than refused — a strand that could not answer a feed
/// would have no reason to exist.
pub type AdvisorConfig {
  AdvisorConfig(
    /// Tools the advisor strand is registered with besides `advise`, in
    /// file order. The default pair is read-only on purpose: an advisor
    /// exists to look at what the primary did and say something about
    /// it, and a second agent that can edit the workspace is a second
    /// writer racing the first.
    tools: List(String),
    /// How many of the primary's steps may pass inside one run before
    /// what it has done so far is offered to the advisor. A run is many
    /// steps long and nothing bounds how long it may get, so without this
    /// a primary that keeps finding tool calls to make is reviewed only
    /// once it finally stops. Zero turns mid-run feeds off and leaves the
    /// run end as the only occasion, which is how the advisor shipped.
    ///
    /// It is a floor rather than a cadence. A feed that arrives while the
    /// advisor is still reading the last one is coalesced away and owed,
    /// and the advisor's own run end pays the debt — so once the reviewer
    /// is busy continuously the real interval is one review, and this
    /// number only decides how soon the first one starts.
    feed_every_steps: Int,
    /// How many reviews a delivered block silences the next one for.
    /// Inside that window a further block is downgraded to a nudge, which
    /// is what stops an advisor that has decided the primary is wrong
    /// from interrupting at every review until it agrees. Zero turns the
    /// window off and lets every block through.
    block_cooldown_reviews: Int,
  )
}

/// The advisor posture a catalogue with no `[advisor]` table gets, and
/// the value each absent key falls back to.
///
/// ## Examples
///
/// ```gleam
/// assert catalog.default_advisor().block_cooldown_reviews == 2
/// ```
///
/// ```gleam
/// assert catalog.default_advisor().feed_every_steps == 20
/// ```
///
pub fn default_advisor() -> AdvisorConfig {
  AdvisorConfig(
    tools: ["fs_read", "grep"],
    feed_every_steps: 20,
    block_cooldown_reviews: 2,
  )
}

/// Parses the optional `[advisor]` table out of the same `loom.toml` the
/// catalogue comes from.
///
/// This standalone reader retains its worded TOML errors. Session loading
/// calls `advisor_from_document` after the catalogue's top-level key check,
/// sharing the parse without changing ownership of the table's validation.
///
/// Total and strict, for the reason `parse_tools` is: an unknown key, a
/// non-string tool name and a negative cooldown are each a worded
/// `Error` the boot halts on, because a mistyped key that silently kept
/// the default would look exactly like a host that ignored the table.
///
/// ## Examples
///
/// ```gleam
/// assert catalog.parse_advisor("") == Ok(catalog.default_advisor())
/// ```
///
/// ```gleam
/// // catalog.parse_advisor("[advisor]\nblock_cooldown_reviews = 0\n")
/// // -> Ok(catalog.AdvisorConfig(tools: ["fs_read", "grep"], ..))
/// ```
///
pub fn parse_advisor(text: String) -> Result(AdvisorConfig, String) {
  use document <- result.try(
    tom.parse(text)
    |> result.map_error(describe_parse_error),
  )
  advisor_from_document(document)
}

/// Reads advisor policy from the catalogue's already parsed document.
/// The standalone `parse_advisor` retains its TOML error wording; both doors use
/// the same table validation and defaults.
///
/// ## Examples
///
/// ```gleam
/// assert catalog.advisor_from_document(dict.new()) == Ok(catalog.default_advisor())
/// ```
@internal
pub fn advisor_from_document(
  document: Dict(String, tom.Toml),
) -> Result(AdvisorConfig, String) {
  case dict.get(document, "advisor") {
    Error(Nil) -> Ok(default_advisor())
    Ok(tom.Table(fields)) | Ok(tom.InlineTable(fields)) -> advisor_table(fields)
    Ok(_other) -> Error("advisor must be an [advisor] table")
  }
}

/// Parses the [advisor] configuration table.
fn advisor_table(
  fields: Dict(String, tom.Toml),
) -> Result(AdvisorConfig, String) {
  use Nil <- result.try(known_keys(
    dict.keys(fields),
    ["tools", "feed_every_steps", "block_cooldown_reviews"],
    "[advisor]",
  ))
  use tools <- result.try(advisor_tools(fields))
  use feed_every_steps <- result.try(advisor_feed_steps(fields))
  use block_cooldown_reviews <- result.try(advisor_cooldown(fields))
  Ok(AdvisorConfig(tools:, feed_every_steps:, block_cooldown_reviews:))
}

// File order, because a tool list is read down rather than looked up,
// and an operator who put the one they care about first should see it
// first. An explicit `tools = []` is honoured as written: an advisor
// that only reasons over the feed it was handed is a posture, not a
// mistake.

// File order, because a tool list is read down rather than looked up,
// and an operator who put the one they care about first should see it
// first. An explicit `tools = []` is honoured as written: an advisor
// that only reasons over the feed it was handed is a posture, not a
// mistake.
/// Parses the tool names list from the advisor table.
fn advisor_tools(
  fields: Dict(String, tom.Toml),
) -> Result(List(String), String) {
  case dict.get(fields, "tools") {
    Ok(tom.Array(items)) ->
      list.try_map(items, fn(item) {
        case item {
          tom.String("") -> Error("advisor.tools names must be non-empty")
          tom.String(tool_name) -> Ok(tool_name)
          _other -> Error("advisor.tools must be an array of tool names")
        }
      })
    Ok(_other) -> Error("advisor.tools must be an array of tool names")
    Error(Nil) -> Ok(default_advisor().tools)
  }
}

// Zero is legal and negative is not, the same split `advisor_cooldown`
// makes and for the same reason. Zero is the operator asking for the
// run-end-only cadence the advisor shipped with, which is a posture; a
// negative interval is a number with no reading at all, and clamping it
// would hide the typo that produced it.

// Zero is legal and negative is not, the same split `advisor_cooldown`
// makes and for the same reason. Zero is the operator asking for the
// run-end-only cadence the advisor shipped with, which is a posture; a
// negative interval is a number with no reading at all, and clamping it
// would hide the typo that produced it.
/// Parses the feed step interval from the advisor table.
fn advisor_feed_steps(fields: Dict(String, tom.Toml)) -> Result(Int, String) {
  case dict.get(fields, "feed_every_steps") {
    Ok(tom.Int(steps)) if steps >= 0 -> Ok(steps)
    Ok(tom.Int(steps)) ->
      Error(
        "advisor.feed_every_steps must not be negative, got "
        <> int.to_string(steps),
      )
    Ok(_other) -> Error("advisor.feed_every_steps must be an integer")
    Error(Nil) -> Ok(default_advisor().feed_every_steps)
  }
}

// Zero is legal and negative is not. Zero is the operator saying every
// block should land, which is a posture a reviewer-shaped advisor might
// want; a negative window is a number with no reading at all, and
// clamping it would hide the typo that produced it.

// Zero is legal and negative is not. Zero is the operator saying every
// block should land, which is a posture a reviewer-shaped advisor might
// want; a negative window is a number with no reading at all, and
// clamping it would hide the typo that produced it.
/// Parses the block cooldown review count from the advisor table.
fn advisor_cooldown(fields: Dict(String, tom.Toml)) -> Result(Int, String) {
  case dict.get(fields, "block_cooldown_reviews") {
    Ok(tom.Int(reviews)) if reviews >= 0 -> Ok(reviews)
    Ok(tom.Int(reviews)) ->
      Error(
        "advisor.block_cooldown_reviews must not be negative, got "
        <> int.to_string(reviews),
      )
    Ok(_other) -> Error("advisor.block_cooldown_reviews must be an integer")
    Error(Nil) -> Ok(default_advisor().block_cooldown_reviews)
  }
}

// --- lookups ---------------------------------------------------------------

/// Finds an entry by catalogue name.
///
/// ## Examples
///
/// ```gleam
/// // catalog.find(catalogue, "baseten-llama")
/// // -> Ok(catalog.CatalogModel(name: "baseten-llama", ..))
/// ```
///
pub fn find(catalog: Catalog, name: String) -> Result(CatalogModel, Nil) {
  list.find(catalog.models, fn(entry) { entry.name == name })
}

/// The entry new strands should be configured with: the head of the
/// main role's chain.
///
/// ## Examples
///
/// ```gleam
/// // catalog.main_model(catalogue) -> Ok(catalog.CatalogModel(..))
/// ```
///
pub fn main_model(catalog: Catalog) -> Result(CatalogModel, Nil) {
  use chain <- result.try(list.key_find(catalog.roles, model.Main))
  use name <- result.try(list.first(chain))
  find(catalog, name)
}

/// The roles whose fallback chain lists the named entry (anywhere in
/// the chain), in canonical role order.
///
/// ## Examples
///
/// ```gleam
/// // catalog.routed_roles(catalogue, "anthropic-opus") -> ["main", "plan"]
/// ```
///
pub fn routed_roles(catalog: Catalog, name: String) -> List(String) {
  catalog.roles
  |> list.filter(fn(route) { list.contains(route.1, name) })
  |> list.map(fn(route) { role_key(route.0) })
}

/// The roles the named entry currently resolves for — the chains it
/// heads, which is what `gateway.resolve` will pick since every
/// catalogue entry is a registered provider.
///
/// ## Examples
///
/// ```gleam
/// // catalog.active_roles(catalogue, "baseten-llama") -> ["main"]
/// ```
///
pub fn active_roles(catalog: Catalog, name: String) -> List(String) {
  catalog.roles
  |> list.filter(fn(route) { list.first(route.1) == Ok(name) })
  |> list.map(fn(route) { role_key(route.0) })
}

/// The names of the configured profiles, sorted. Empty when the file defines
/// none, which is the configuration every file written before profiles is.
///
/// ## Examples
///
/// ```gleam
/// // catalog.profile_names(catalogue) -> ["deepseek", "gemini"]
/// ```
///
pub fn profile_names(catalog: Catalog) -> List(String) {
  list.map(catalog.profiles, fn(named) { named.name })
}

/// The catalogue a session using the named profile routes by: the same
/// entries, servers and profiles, with `roles` replaced by the profile's
/// complete role set. The profile itself stays in `profiles`, so `chosen`
/// below still finds its sandbox, tool ceiling and approval ceiling afterwards.
/// Every consumer of roles reads `Catalog.roles` (or the
/// gateway `gateway` builds from it), so a catalogue returned here is all a
/// session needs to be consistent: the gateway's chains, the `models` listing's
/// role columns, the main model a new strand starts on and the vision
/// admission all follow the profile and none reads the default table.
///
/// The refusal names the profiles that do exist, because it is what an
/// operator who mistyped `--model-profile` reads.
///
/// ## Examples
///
/// ```gleam
/// // catalog.select_profile(catalogue, "deepseek")
/// // -> Ok(catalog.Catalog(..catalogue, roles: [..]))
/// ```
///
/// ```gleam
/// // catalog.select_profile(catalogue, "nope")
/// // -> Error("unknown profile \"nope\"; the configuration defines: a, b")
/// ```
///
pub fn select_profile(
  catalog: Catalog,
  name: String,
) -> Result(Catalog, String) {
  case list.find(catalog.profiles, fn(named) { named.name == name }) {
    Ok(Profile(roles:, ..)) -> Ok(Catalog(..catalog, roles:))
    Error(Nil) -> Error(unknown_profile(profile_names(catalog), name))
  }
}

/// The profile a session on `name` is run under, from a catalogue that has
/// already applied it or not: `select_profile` changes the roles and keeps the
/// profile tables, so a session that stored only the name reads the rest of the
/// profile at every open. `Error(Nil)` when the catalogue defines no such
/// profile.
///
/// ## Examples
///
/// ```gleam
/// // catalog.chosen(catalogue, "deepseek") -> Ok(catalog.Profile(..))
/// ```
pub fn chosen(catalog: Catalog, name: String) -> Result(Profile, Nil) {
  list.find(catalog.profiles, fn(named) { named.name == name })
}

/// The word that stands for "no profile" wherever a person types one: the
/// `/profile` slash command in the terminal and on the page. It is the default
/// `[roles]` table, which is what a session created without `--model-profile`
/// routes by. A `[profiles.default]` table is refused at load, so the word can
/// never also name a profile (protocol-change/082).
///
/// ## Examples
///
/// ```gleam
/// assert catalog.default_profile == "default"
/// ```
///
pub const default_profile = "default"

/// A strand-bearing role whose head moves between two role tables: the entry a
/// strand following that role holds now, and the entry it should hold after.
///
/// Only the roles a strand is seeded from are listed, in the order a tie is
/// resolved (`main`, then `subagent`, then `advisor`), matching how
/// `client/wiring` reads a strand's role from its model. The request-level
/// roles (`plan`, `summarize`, `vision`) have no strand and are read from the
/// gateway at each request, so they are not retargeted.
///
/// ## Examples
///
/// ```gleam
/// // catalog.Retarget(role: model.Main, from: sol, to: daybreak)
/// ```
///
pub type Retarget {
  Retarget(
    /// The role whose head changed.
    role: model.Role,
    /// The entry that headed the role under the table being left.
    from: CatalogModel,
    /// The entry that heads the role under the table being entered.
    to: CatalogModel,
  )
}

/// The strand-bearing roles whose head differs between the table `leaving`
/// routes by and the one `entering` routes by, in tie-break order. A role that
/// either table does not route, or whose head is the same entry, is left out.
///
/// A strand follows a role while its model is that role's head, because that is
/// the model a role seeds it with. A strand whose model is not the head of any
/// role in `leaving` was chosen by hand, with `/model`, and the caller leaves
/// it alone. A hand choice of an entry that happens to head a role is
/// indistinguishable from following it, and moves with it; the stored model is
/// the only record there is.
///
/// ## Examples
///
/// ```gleam
/// // catalog.retargets(codex, codex_blue)
/// // -> [catalog.Retarget(role: model.Main, from: sol, to: daybreak)]
/// ```
///
pub fn retargets(leaving: Catalog, entering: Catalog) -> List(Retarget) {
  list.filter_map(
    [model.Main, model.Subagent, advisor_role, router_role],
    fn(role) {
      use from <- result.try(role_head(leaving, role))
      use to <- result.try(role_head(entering, role))

      // Retarget if model provider or model_id changed.
      case from.name == to.name && from.model_id == to.model_id {
        True -> Error(Nil)
        False -> Ok(Retarget(role:, from:, to:))
      }
    },
  )
}

// The entry heading a role's chain, which is what `gateway.resolve` picks and
// what a strand seeded from the role holds.
fn role_head(catalog: Catalog, role: model.Role) -> Result(CatalogModel, Nil) {
  use chain <- result.try(list.key_find(catalog.roles, role))
  use name <- result.try(list.first(chain))
  find(catalog, name)
}

/// The keys of the `[models.<key>]` entries a session may be created on, in the
/// order the catalogue keeps (sorted by key). A key longer than
/// `storage/catalogue.model_key_limit` bytes is left out: the catalogue column,
/// the wire and the web form all stop there, so such a key could not be
/// remembered with the session (protocol-change/080).
///
/// ## Examples
///
/// ```gleam
/// // catalog.model_keys(catalogue) -> ["anthropic-opus", "baseten-glm"]
/// ```
///
pub fn model_keys(catalog: Catalog) -> List(String) {
  catalog.models
  |> list.map(fn(entry) { entry.name })
  |> list.filter(stored_catalogue.is_model_key)
}

/// The catalogue a session pinned to the named model routes by: the same
/// entries, servers and profiles, with the `main` role replaced by the one-entry
/// chain `[key]` and every other role as it was. It is applied after
/// `select_profile`, so a profile's roles are the base the model is laid over
/// (protocol-change/080).
///
/// The `main` chain has no fallbacks afterwards: the session runs on the chosen
/// entry or fails. The refusal names the keys that exist, as `select_profile`'s
/// names the profiles.
///
/// ## Examples
///
/// ```gleam
/// // catalog.select_model(catalogue, "flash")
/// // -> Ok(catalog.Catalog(..catalogue, roles: [#(model.Main, ["flash"]), ..]))
/// ```
///
/// ```gleam
/// // catalog.select_model(catalogue, "nope")
/// // -> Error("unknown model \"nope\"; the configuration defines: a, b")
/// ```
///
pub fn select_model(catalog: Catalog, key: String) -> Result(Catalog, String) {
  case find(catalog, key) {
    Ok(_entry) ->
      Ok(
        Catalog(
          ..catalog,
          roles: override_roles(catalog.roles, [#(model.Main, [key])]),
        ),
      )
    Error(Nil) -> Error(unknown_model(model_keys(catalog), key))
  }
}

/// The refusal for a model key the configuration does not define, naming the
/// ones it does. `select_model`, the daemon's check at session creation and the
/// web form's refusal all word it here, as `unknown_profile` does for profiles.
///
/// ## Examples
///
/// ```gleam
/// assert catalog.unknown_model([], "x")
///   == "unknown model \"x\"; the configuration defines no models"
/// assert catalog.unknown_model(["a", "b"], "x")
///   == "unknown model \"x\"; the configuration defines: a, b"
/// ```
///
pub fn unknown_model(known: List(String), key: String) -> String {
  let prefix = "unknown model \"" <> key <> "\"; the configuration defines"

  // Format list of known model keys.

  // Format list of known profile names.
  case known {
    [] -> prefix <> " no models"
    known -> prefix <> ": " <> string.join(known, ", ")
  }
}

/// The refusal for a profile name the configuration does not define, naming
/// the ones it does. `select_profile`, the daemon's check at session creation
/// and the web form's refusal all word it here, so the same mistake reads the
/// same everywhere.
///
/// ## Examples
///
/// ```gleam
/// assert catalog.unknown_profile([], "x")
///   == "unknown profile \"x\"; the configuration defines no profiles"
/// assert catalog.unknown_profile(["a", "b"], "x")
///   == "unknown profile \"x\"; the configuration defines: a, b"
/// ```
///
pub fn unknown_profile(known: List(String), name: String) -> String {
  let prefix = "unknown profile \"" <> name <> "\"; the configuration defines"

  // Decide how known determines unknown_profile validation.
  case known {
    [] -> prefix <> " no profiles"
    known -> prefix <> ": " <> string.join(known, ", ")
  }
}

// A role as the `[roles]` table keys it, which is what these two
// listings report. `provider/model.role_to_string` is the wrong renderer
// here: it prefixes an application role with `custom:` so an error
// message about a durable summary can say which kind it met, and an
// operator reading a listing back should instead meet the word they
// typed. Every variant is named rather than delegated, so a further role
// reaches this decision through the compiler.

// A role as the `[roles]` table keys it, which is what these two
// listings report. `provider/model.role_to_string` is the wrong renderer
// here: it prefixes an application role with `custom:` so an error
// message about a durable summary can say which kind it met, and an
// operator reading a listing back should instead meet the word they
// typed. Every variant is named rather than delegated, so a further role
// reaches this decision through the compiler.
/// Maps a Role enum into its configuration key string.
fn role_key(role: model.Role) -> String {
  // Match role to string key.
  case role {
    model.Main -> "main"
    model.Subagent -> "subagent"
    model.Plan -> "plan"
    model.Summarize -> "summarize"
    model.Vision -> "vision"
    model.Custom(name:) -> name
  }
}

/// The wire name of a dialect, as the `models` listing carries it.
///
/// ## Examples
///
/// ```gleam
/// assert catalog.dialect_to_string(catalog.Anthropic) == "anthropic"
/// ```
///
pub fn dialect_to_string(dialect: Dialect) -> String {
  case dialect {
    Anthropic -> "anthropic"
    OpenAiCompatible -> "openai"
    OpenAiResponses -> "openai-responses"
    CodexSubscription(profile: _) -> "codex-subscription"
    ClaudeAgent(command: _) -> "claude-agent"
    Gemini -> "gemini"
  }
}

/// Whether a dialect's request carries the output limit the caller asks for.
///
/// This is a property of the wire adapter, never of a model: it says whether
/// the provider is told to stop at `max_output_tokens`, so whether the number
/// bounds what the provider can bill for the answer. The `case` names every
/// dialect with no wildcard, so adding a dialect does not compile until
/// someone reads that dialect's adapter and decides.
///
/// Each dialect has exactly one way to authenticate and one way to build its
/// request, so the answer holds for every way it can be used. Evidence, read
/// from the adapters:
///
/// - `Anthropic`: `max_tokens`, `provider/adapter/anthropic.gleam:202-218`.
/// - `OpenAiCompatible`: `max_completion_tokens`,
///   `provider/adapter/openai.gleam:138-159`.
/// - `Gemini`: `maxOutputTokens`, `provider/adapter/gemini.gleam:155-159`.
/// - `OpenAiResponses` builds its body in `PublicApi` mode, which sends
///   `max_output_tokens`
///   (`provider/internal/responses_request.gleam:84,150-162`).
/// - `CodexSubscription` builds its body in `Subscription` mode, whose option
///   list is empty (`responses_request.gleam:122,162`), so nothing is sent.
///
/// - `ClaudeAgent` sends no request body of its own. The agent is started with
///   the limit in its environment (`client/claude_agent/launch.environment`)
///   and puts it in every request.
///
/// ## Examples
///
/// ```gleam
/// assert catalog.output_cap(catalog.Anthropic) == catalog.CapSent
/// assert catalog.output_cap(catalog.CodexSubscription(profile: "default"))
///   == catalog.CapNotSent
/// ```
///
pub fn output_cap(dialect: Dialect) -> OutputCap {
  case dialect {
    Anthropic -> CapSent
    OpenAiCompatible -> CapSent
    OpenAiResponses -> CapSent
    Gemini -> CapSent
    ClaudeAgent(command: _) -> CapSent
    CodexSubscription(profile: _) -> CapNotSent
  }
}

// --- the provider gateway --------------------------------------------------

/// An entry's dispatch identity with its static model facts — what the
/// gateway's role chains carry and durable state stores.
///
/// ## Examples
///
/// ```gleam
/// // catalog.resolved(entry).provider == entry.name
/// ```
///
pub fn resolved(entry: CatalogModel) -> model.ResolvedModel {
  model.ResolvedModel(
    provider: entry.name,
    model_id: entry.model_id,
    thinking: entry.thinking,
    context_window: entry.context_window,
    max_output_tokens: entry.max_output_tokens,
  )
}

/// Builds the provider gateway from the catalogue: one registered
/// provider per entry (named by the entry, carrying its dialect,
/// base URL, and key name) and one route per role table row. Keys stay
/// in the secret store, read at dispatch — building a gateway from a
/// keyless environment succeeds and fails in-band per request.
///
/// ## Examples
///
/// ```gleam
/// // catalog.gateway(catalogue,
/// //   transport: http.httpc_transport(),
/// //   secrets: secret.env(),
/// //   clock: clock,
/// // )
/// ```
///
pub fn gateway(
  catalog: Catalog,
  transport transport: Transport,
  secrets secrets: SecretStore,
  clock clock: Clock,
) -> provider_gateway.Gateway {
  let registered =
    list.fold(
      catalog.models,
      provider_gateway.new(transport:, secrets:, clock:),
      fn(gateway, entry) {
        provider_gateway.add_provider(gateway, provider_config(entry))
        |> priced(entry)
        |> cyber_selected(entry)
        |> tier_selected(entry)
        |> provider_gateway.with_image_limit(
          entry.name,
          entry.model_id,
          entry.max_images,
        )
      },
    )
  list.fold(catalog.roles, registered, fn(gateway, route) {
    let #(role, names) = route
    let chain =
      list.filter_map(names, fn(name) {
        find(catalog, name)
        |> result.map(resolved)
      })
    provider_gateway.route(gateway, role, chain)
  })
}

// A rate card is attached under the entry's own name, which is also the
// provider name the gateway registers and the durable identity a strand
// stores — so the card that prices a settlement is always the card written
// beside the model that produced it, fallback walks included.

// A rate card is attached under the entry's own name, which is also the
// provider name the gateway registers and the durable identity a strand
// stores — so the card that prices a settlement is always the card written
// beside the model that produced it, fallback walks included.
/// Attaches rate pricing cards to registered provider entry.
fn priced(
  gateway: provider_gateway.Gateway,
  entry: CatalogModel,
) -> provider_gateway.Gateway {
  // Attach price table if defined.
  case entry.pricing {
    Some(card) -> provider_gateway.price(gateway, entry.name, card)
    None -> gateway
  }
}

// Access follows the configured endpoint name just as pricing does. The
// provider still owns approval and compatibility; this only selects a program.

// Access follows the configured endpoint name just as pricing does. The
// provider still owns approval and compatibility; this only selects a program.
/// Applies cyber access program configuration to gateway.
fn cyber_selected(
  gateway: provider_gateway.Gateway,
  entry: CatalogModel,
) -> provider_gateway.Gateway {
  // Configure cyber access if specified.
  case entry.cyber_access {
    None -> gateway
    Some(program) ->
      provider_gateway.with_cyber_access(gateway, entry.name, program)
  }
}

// Each route attempt selects its own tier, including explicit default and
// omitted selections on fallbacks after a fast endpoint fails.

// Each route attempt selects its own tier, including explicit default and
// omitted selections on fallbacks after a fast endpoint fails.
/// Applies service tier selection to gateway.
fn tier_selected(
  gateway: provider_gateway.Gateway,
  entry: CatalogModel,
) -> provider_gateway.Gateway {
  // Configure service tier if specified.
  case entry.service_tier {
    None -> gateway
    Some(tier) -> provider_gateway.with_service_tier(gateway, entry.name, tier)
  }
}

/// Maps a CatalogModel into provider gateway configuration.
fn provider_config(entry: CatalogModel) -> provider_gateway.ProviderConfig {
  // Map dialect to specific ProviderConfig record.
  case entry.dialect {
    Anthropic ->
      provider_gateway.AnthropicProvider(
        name: entry.name,
        base_url: entry.base_url,
        api_key_secret: entry.api_key_env,
      )
    OpenAiCompatible ->
      provider_gateway.OpenAiCompatibleProvider(
        name: entry.name,
        base_url: entry.base_url,
        api_key_secret: entry.api_key_env,
      )
    OpenAiResponses ->
      provider_gateway.OpenAiResponsesProvider(
        name: entry.name,
        base_url: entry.base_url,
        api_key_secret: entry.api_key_env,
      )
    CodexSubscription(profile:) ->
      provider_gateway.CodexSubscriptionProvider(name: entry.name, profile:)
    ClaudeAgent(command:) ->
      provider_gateway.ClaudeAgentProvider(
        name: entry.name,
        command:,
        token_secret: entry.api_key_env,
      )
    Gemini ->
      provider_gateway.GeminiProvider(
        name: entry.name,
        base_url: entry.base_url,
        api_key_secret: entry.api_key_env,
      )
  }
}
