//// `extension.toml` — an extension's own account of itself, decoded
//// totally.
////
//// The manifest is the source of truth for what an extension *is*: its
//// name, the tools it registers, the schemas the model is shown, and the
//// network policy the broker will compose from at dispatch. `loom.toml`
//// gains nothing per extension, and the install record is the approval —
//// so if this decoder is loose, there is nothing downstream to catch it.
////
//// ## Flow
////
//// `decode` → `tier_field` → `jailed_body` or `profile_body` → `absent`
////
//// 1. `decode` parses the TOML, refuses any top-level key outside the
////    closed list through `known_keys`, and reads the identity with
////    `name_field`.
//// 2. `tier_field` decides what the extension is, and the body for that
////    tier decodes only the tables the tier may declare.
//// 3. `jailed_body` reads code: `tools_of` (each `tool_of` checks its
////    schema with `schema_exists` and its entry with `module_exists`),
////    `hooks_of`, and `net_of` with its `secrets_of`.
//// 4. `profile_body` reads data: `profiles_of`, which defers to the
////    loom.toml profile decoder, and `checks_of` for the fixtures that
////    prove a profile.
//// 5. `absent` refuses the other tier's tables by name, with
////    `runs_no_code` saying why a profile cannot carry code.
////
//// # Unknown keys are errors, everywhere
////
//// The same rule `client/catalog` holds `loom.toml` to, for the same
//// reason and one turn sharper. A typoed `api_key_env` in a catalogue
//// dispatches with the wrong key name and fails confusingly; a typoed
//// `hosts` in an extension's `[net]` table would silently widen or narrow
//// what the broker will reach on the extension's behalf. So every table
//// here has a closed key list, and a key outside it refuses the manifest
//// naming both the table and the key.
////
//// The `[client]` table the design note reserves for a later ruling is
//// therefore refused today, by construction rather than by a special
//// case: it is not on the top-level list.
////
//// # What this decoder cannot check alone
////
//// Three rules need the tree beside the manifest, so `decode` takes it:
//// a tool's `parameters` must name a file under `schema/` that exists and
//// parses as JSON; a tool's `entry` must name a module the package
//// actually ships; and a secret's `host` must be one of `[net].hosts`.
//// Each of the three is a promise the manifest makes about something
//// else, and a promise checked at install is one the dispatch path never
//// has to re-check.
////
//// # Tiers and hooks
////
//// `tier` decodes `"jailed"` and `"profile"`. A harness-resident body is
//// phase 4 and there is no loader for one, so a manifest naming that tier
//// is refused saying so rather than installed and ignored. `[[hook]]` is
//// accepted from phase 3 on: the event must be one of the nine the ruling
//// fixes and the entry must name a module the package ships, both checked
//// here so that the hook bus never has to re-check either.
////
//// # The two tiers declare disjoint things
////
//// A jailed extension is code: at least one `[[tool]]`, any `[[hook]]`s,
//// and a `[net]` policy. A profile extension (ADR-016 §3) is data: at
//// least one `[lsp.<name>]` language profile and any `[[check]]`s that
//// prove one against a fixture. Each tier refuses the other's tables by
//// name rather than ignoring them, because a table ignored is a promise
//// the author believes was kept: a `[[tool]]` in a profile would install
//// and never run, and an `[lsp]` in a jailed extension would install and
//// never start a server. A profile's tables are decoded by
//// `client/lsp/profile.decode_servers`, the decoder `loom.toml` uses, so a
//// profile means the same thing in either file and is refused with the
//// same words.

import client/extension/live_contract
import client/lsp/profile.{type LspServer}
import core/path_segments
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import tom

/// The directory a tool's JSON schema must live under.
pub const schema_directory = "schema/"

/// The tier whose body runs in a jailed satellite.
pub const jailed_tier = "jailed"

/// The tier that ships language profiles and runs nothing (ADR-016 §3).
pub const profile_tier = "profile"

/// The directory a `[[check]]` runs against when it names none.
pub const default_fixture = "fixture"

/// The HTTP methods `[net].methods` may name.
///
/// A closed list checked at install rather than at dispatch, because
/// `broker/egress.Method` is a closed type: a name outside this list has
/// no value to become, so a manifest carrying one would translate to a
/// policy permitting *nothing* while still reading as though it permitted
/// something. `methods = ["get"]` is the case that matters — it installs
/// clean and then refuses every request the extension makes.
pub const http_methods = ["GET", "POST", "PUT", "DELETE", "PATCH", "HEAD"]

/// `session_start`: the session server booted the extension.
pub const session_start_event = "session_start"

/// `before_agent_start`: a run was accepted, before planning.
pub const before_agent_start_event = "before_agent_start"

/// `context`: before each provider request. A chained transform rather
/// than a notification, so it never travels the bus.
pub const context_event = "context"

/// `tool_call`: a tool call was planned, before dispatch.
pub const tool_call_event = "tool_call"

/// `tool_result`: a tool settled, before the reply is committed. The
/// second chained transform.
pub const tool_result_event = "tool_result"

/// `agent_end`: a run reached a terminal state.
pub const agent_end_event = "agent_end"

/// `agent_settled`: the run and every follow-up it queued are done.
pub const agent_settled_event = "agent_settled"

/// `before_compact`: the runtime decided to compact, before the summary
/// generation starts. A notification carrying an optional note, never a
/// veto — nothing an extension answers can stop the compaction.
pub const before_compact_event = "before_compact"

/// `usage`: one cost-ledger row was committed. Notify-only.
pub const usage_event = "usage"

/// The hook events the ruling fixes, in the table's order. The whole
/// vocabulary: an event outside this list refuses the manifest naming
/// what it takes, and the harness has one slot per name here.
pub const hook_events = [
  session_start_event, before_agent_start_event, context_event, tool_call_event,
  tool_result_event, agent_end_event, agent_settled_event, before_compact_event,
  usage_event,
]

/// Where an extension's body runs, or that it has none.
///
/// Tier H, a harness-resident body, is phase 4 and there is no loader for
/// one, so it is not a variant here: a type with a constructor nothing can
/// produce would let a `case` arm be written for a state that cannot
/// exist. The *word* is still refused by name, in `tier_field`, so a
/// manifest asking for it reads "not yet installable" rather than "unknown
/// value".
pub type Tier {
  /// Tier J: the body runs in a jailed satellite under the extension
  /// seam. It registers tools and hooks and is vetted and compiled at
  /// install.
  Jailed

  /// A profile extension: language-server profiles and the checks that
  /// prove them, and nothing that runs. Its install neither vets nor
  /// compiles, so it needs no code-mode toolchain (ADR-016 §3).
  Profile
}

/// What a `[[check]]` asks the language server.
pub type CheckQuery {
  /// `lsp_definition`: where the symbol is defined.
  Definition

  /// `lsp_references`: where the symbol is used.
  References
}

/// One place a check expects an answer at, written `"path:line"` in the
/// manifest.
pub type Site {
  Site(
    /// Relative to the fixture, `/`-separated, with no empty, `.` or `..`
    /// component, so it compares with the path a server answers.
    path: String,
    /// One-based, as an editor and the `lsp_*` tools count lines.
    line: Int,
  )
}

/// One `[[check]]`: a query the profile's server must answer with exactly
/// the expected sites, as a set, against a fixture the extension ships
/// (ADR-016 §5).
///
/// Decoded and kept at install; nothing runs one at install or at boot.
pub type Check {
  Check(
    /// The `[lsp.<name>]` server the check queries, one of this
    /// manifest's own.
    server: String,
    /// The directory in the extension's tree the check runs against,
    /// holding at least one file; `fixture` when omitted.
    fixture: String,
    /// What is asked.
    query: CheckQuery,
    /// The symbol the query names, spelled as the tools take it.
    symbol: String,
    /// The fixture-relative file the symbol is looked up from, when the
    /// symbol alone does not place it.
    path: Option(String),
    /// A one-based line in `path`; never present without `path`.
    line: Option(Int),
    /// The sites the answer must equal, as a set. Never empty.
    expect: List(Site),
  )
}

/// One tool the extension registers.
pub type Tool {
  Tool(
    /// The name the model calls, `[a-z][a-z0-9_]*`.
    name: String,
    /// The description rendered to the model, as a built-in tool's is.
    description: String,
    /// The one-line entry in the available-tools section, adopted from
    /// pi's `promptSnippet`.
    ///
    /// Required here, where pi's is optional, and the divergence is
    /// deliberate: pi *omits* a custom tool from that section when it has
    /// no snippet, so an author who forgets one ships a tool the model is
    /// never told about and cannot debug. Making it required turns that
    /// into an install-time refusal naming the tool.
    prompt_snippet: String,
    /// A path under `schema/` naming the tool's JSON Schema.
    parameters: String,
    /// The Gleam module in `src/` implementing `ext.Tool`.
    entry: String,
    /// How long one call may take.
    timeout_ms: Int,
  )
}

/// One hook the extension registers. Phase 3.
pub type Hook {
  Hook(event: String, entry: String)
}

/// One secret binding: the *name* of an environment variable, the host it
/// is for, and the header the broker puts its value in.
///
/// The value is never here, and never in any file. `api_key_env` in
/// `client/catalog` established that a key's name is configuration; this
/// is the same rule one layer down, applied to a request the broker makes
/// on the extension's behalf, so the extension's own source never sees
/// the key and the jail never holds it.
pub type Secret {
  Secret(env: String, host: String, header: String)
}

/// The egress policy the broker composes from at dispatch.
pub type Net {
  Net(
    /// Exact host names, no wildcards. A request to any other host is
    /// refused in band naming this list.
    hosts: List(String),
    /// The HTTP methods permitted.
    methods: List(String),
    /// The largest response body the broker will hand back.
    max_response_bytes: Int,
    /// A lifetime admission ceiling per execution, the same shape as the
    /// orchestration seam's spawn ceiling and for the same reason: a loop
    /// otherwise pays nothing.
    requests_per_call: Int,
    /// The secret bindings, each for a host in `hosts`.
    secrets: List(Secret),
  )
}

/// A decoded `extension.toml`.
///
/// The two tiers fill disjoint halves: a `Jailed` manifest has at least
/// one tool, and no profiles or checks; a `Profile` manifest has at least
/// one profile, and no tools or hooks and the empty net policy.
pub type Manifest {
  Manifest(
    name: String,
    version: String,
    description: String,
    license: String,
    tier: Tier,
    tools: List(Tool),
    hooks: List(Hook),
    net: Net,
    /// The `[lsp.<name>]` profiles, sorted by name as
    /// `profile.decode_servers` returns them.
    lsp: List(LspServer),
    /// The `[[check]]`s, in file order.
    checks: List(Check),
  )
}

/// What the tree tells the decoder that the manifest cannot tell itself:
/// which schema files exist and parse, and which modules the package
/// ships.
pub type Surroundings {
  Surroundings(
    /// `#(path relative to the tree root, contents)` for every file that
    /// decodes as text.
    files: List(#(String, String)),
    /// The module names `src/` ships, e.g. `weather/forecast`.
    modules: List(String),
  )
}

/// The empty net policy: an extension that names no `[net]` table reaches
/// nothing, which is the deny-by-default the whole design rests on.
///
/// ## Examples
///
/// ```gleam
/// assert manifest.no_net().hosts == []
/// ```
///
pub fn no_net() -> Net {
  Net(
    hosts: [],
    methods: [],
    max_response_bytes: 0,
    requests_per_call: 0,
    secrets: [],
  )
}

/// Decodes an `extension.toml` against the tree it came with.
///
/// Total: every failure is a sentence naming the table and the key. The
/// first failure wins, because a manifest is small and an author fixes
/// them one at a time — unlike vetting, where the whole list is what a
/// model needs in one turn.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(decoded) = manifest.decode(text, surroundings)
/// assert decoded.tier == manifest.Jailed
/// ```
///
pub fn decode(
  text: String,
  surroundings: Surroundings,
) -> Result(Manifest, String) {
  use document <- result.try(tom.parse(text) |> result.map_error(parse_reason))
  use Nil <- result.try(known_keys(
    dict.keys(document),
    ["extension", "tool", "hook", "net", "lsp", "check", "live"],
    "the top level",
  ))
  use _live <- result.try(live_contract.decode(text, surroundings.modules))
  use extension <- result.try(table(document, "extension"))
  use Nil <- result.try(known_keys(
    dict.keys(extension),
    ["name", "version", "description", "license", "tier"],
    "[extension]",
  ))
  use name <- result.try(name_field(extension, "[extension]", "name"))
  use version <- result.try(required(extension, "[extension]", "version"))
  use description <- result.try(required(
    extension,
    "[extension]",
    "description",
  ))
  use license <- result.try(required(extension, "[extension]", "license"))
  use tier <- result.try(tier_field(extension))

  // The tier decides which tables the rest of the document may hold, so
  // it is read before any of them.
  use body <- result.try(case tier {
    Jailed -> jailed_body(document, surroundings)
    Profile -> profile_body(document, surroundings)
  })

  Ok(Manifest(
    name:,
    version:,
    description:,
    license:,
    tier:,
    tools: body.tools,
    hooks: body.hooks,
    net: body.net,
    lsp: body.lsp,
    checks: body.checks,
  ))
}

/// The tier an `extension.toml` names, read without decoding the rest.
///
/// The install asks this first, because the tier decides which pipeline
/// the tree takes: a jailed tree is pruned and vetted before its manifest
/// is decoded, and a profile tree is pruned by what its manifest says it
/// needs. An `Error` is the text that stopped the answer, and the caller
/// takes the jailed pipeline, whose own steps then refuse the manifest
/// with the message they always gave.
///
/// ## Examples
///
/// ```gleam
/// assert manifest.declared_tier("[extension]\ntier = \"profile\"\n")
///   == Ok(manifest.Profile)
/// ```
///
pub fn declared_tier(text: String) -> Result(Tier, String) {
  use document <- result.try(tom.parse(text) |> result.map_error(parse_reason))
  use extension <- result.try(table(document, "extension"))
  tier_field(extension)
}

// What the tables after `[extension]` decoded to. The two tiers fill
// disjoint halves of it; see `Manifest`.
type Body {
  Body(
    tools: List(Tool),
    hooks: List(Hook),
    net: Net,
    lsp: List(LspServer),
    checks: List(Check),
  )
}

/// Decodes the tables declaring code execution for a jailed extension.
///
/// A jailed extension keeps every rule it had, and refuses the two tables
/// a profile carries by name: an `[lsp]` here would install and never
/// start a server, since the jailed tier's approval covers no profile.
fn jailed_body(
  document: Dict(String, tom.Toml),
  surroundings: Surroundings,
) -> Result(Body, String) {
  use Nil <- result.try(absent(
    document,
    "lsp",
    "a jailed extension declares no language profile; [lsp] belongs in a"
      <> " tier = \"profile\" extension",
  ))
  use Nil <- result.try(absent(
    document,
    "check",
    "a jailed extension declares no language profile to check; [[check]]"
      <> " belongs in a tier = \"profile\" extension",
  ))
  use tools <- result.try(tools_of(document, surroundings))
  use hooks <- result.try(hooks_of(document, surroundings))
  use net <- result.try(net_of(document))
  Ok(Body(tools:, hooks:, net:, lsp: [], checks: []))
}

/// Decodes the tables declaring language server profiles and check fixtures.
///
/// A profile extension runs no code, so the three tables that would make
/// it run some are refused by name before anything else is read. Nothing
/// here vets or compiles, and a table the install ignored would be a tool
/// the model is never offered or a host nothing ever reaches.
fn profile_body(
  document: Dict(String, tom.Toml),
  surroundings: Surroundings,
) -> Result(Body, String) {
  use Nil <- result.try(absent(document, "tool", runs_no_code("[[tool]]")))
  use Nil <- result.try(absent(document, "hook", runs_no_code("[[hook]]")))
  use Nil <- result.try(absent(document, "net", runs_no_code("[net]")))
  use lsp <- result.try(profiles_of(document))
  use checks <- result.try(checks_of(document, lsp, surroundings))
  Ok(Body(tools: [], hooks: [], net: no_net(), lsp:, checks:))
}

fn runs_no_code(table: String) -> String {
  "a profile extension runs no code; " <> table <> " is not allowed"
}

/// Asserts that a forbidden table key is absent from the parsed manifest.
fn absent(
  document: Dict(String, tom.Toml),
  key: String,
  refusal: String,
) -> Result(Nil, String) {
  case dict.has_key(document, key) {
    False -> Ok(Nil)
    True -> Error(refusal)
  }
}

// --- [lsp] -----------------------------------------------------------------

/// Decodes the [lsp] table into configured language server profiles.
///
/// Handed to the one profile decoder `loom.toml` uses, with the refusal
/// `client/catalog` gives for an `[lsp]` that is not a table, so a profile
/// copied between the two files is judged by the same rules in the same
/// words.
fn profiles_of(
  document: Dict(String, tom.Toml),
) -> Result(List(LspServer), String) {
  // Extract the raw lsp table entries dictionary from the document.
  use tables <- result.try(case dict.get(document, "lsp") {
    Ok(tom.Table(entries)) | Ok(tom.InlineTable(entries)) -> Ok(entries)
    Ok(_other) -> Error("lsp must be a table of [lsp.<name>] entries")
    Error(Nil) -> Ok(dict.new())
  })

  use servers <- result.try(profile.decode_servers(tables))

  // Enforce that at least one profile server is declared.
  case servers {
    [] -> Error("a profile extension declares at least one [lsp.<name>]")
    [_, ..] -> Ok(servers)
  }
}

// --- [[check]] -------------------------------------------------------------

/// Decodes all [[check]] entries validating profile servers with test fixtures.
///
/// Checks are numbered from one in the refusals, since a check has no name
/// of its own and an author counts tables from the top of the file.
fn checks_of(
  document: Dict(String, tom.Toml),
  servers: List(LspServer),
  surroundings: Surroundings,
) -> Result(List(Check), String) {
  use entries <- result.try(array_of_tables(document, "check"))
  let names = list.map(servers, fn(server) { server.name })
  entries
  |> list.index_map(fn(fields, index) { #(index + 1, fields) })
  |> list.try_map(fn(entry) {
    check_of(
      entry.1,
      "[[check]] " <> int.to_string(entry.0),
      names,
      surroundings,
    )
  })
}

/// Decodes and validates one [[check]] entry.
fn check_of(
  fields: Dict(String, tom.Toml),
  place: String,
  servers: List(String),
  surroundings: Surroundings,
) -> Result(Check, String) {
  use Nil <- result.try(known_keys(
    dict.keys(fields),
    ["server", "fixture", "query", "symbol", "path", "line", "expect"],
    place,
  ))
  use server <- result.try(required(fields, place, "server"))

  // A check against a server this manifest does not declare could only
  // ever run against whatever `loom.toml` happens to call that name,
  // which is not the profile the check claims to prove.
  use Nil <- result.try(case list.contains(servers, server) {
    True -> Ok(Nil)
    False ->
      Error(
        place
        <> ".server names "
        <> server
        <> ", which is not one of this manifest's [lsp] servers ("
        <> string.join(servers, ", ")
        <> ")",
      )
  })

  use fixture <- result.try(fixture_field(fields, place, surroundings))
  use query <- result.try(query_field(fields, place))
  use symbol <- result.try(required(fields, place, "symbol"))
  use path <- result.try(optional_path(fields, place))
  use line <- result.try(optional_line(fields, place))

  // A line is a position in one file, so a line with no file names no
  // position at all.
  use Nil <- result.try(case path, line {
    None, Some(_line) ->
      Error(place <> ".line needs a path: a line is a position in one file")
    None, None | Some(_path), _ -> Ok(Nil)
  })

  use expect <- result.try(sites_of(fields, place))
  Ok(Check(server:, fixture:, query:, symbol:, path:, line:, expect:))
}

/// Resolves and validates the fixture directory path within the extension tree.
///
/// The fixture is a directory of the extension's own tree, and the next
/// step copies it into a scratch workspace, so it must hold something: a
/// fixture that names nothing is a check that proves nothing.
fn fixture_field(
  fields: Dict(String, tom.Toml),
  place: String,
  surroundings: Surroundings,
) -> Result(String, String) {
  let at = place <> ".fixture"

  // Use the explicit fixture path if given, or fall back to default.
  use written <- result.try(case dict.get(fields, "fixture") {
    Error(Nil) -> Ok(default_fixture)
    Ok(_present) -> required(fields, place, "fixture")
  })

  use fixture <- result.try(relative_path(at, written, "the extension's tree"))
  let beneath = fixture <> "/"

  // Ensure that the fixture path actually contains files in the tree.
  case
    list.any(surroundings.files, fn(file) {
      string.starts_with(file.0, beneath)
    })
  {
    True -> Ok(fixture)
    False ->
      Error(
        at
        <> " names "
        <> fixture
        <> ", which holds no file in the extension's tree",
      )
  }
}

/// Decodes and validates the check query kind string into a domain variant.
fn query_field(
  fields: Dict(String, tom.Toml),
  place: String,
) -> Result(CheckQuery, String) {
  use query <- result.try(required(fields, place, "query"))

  // Match against supported LSP check query operations.
  case query {
    "definition" -> Ok(Definition)
    "references" -> Ok(References)
    other ->
      Error(
        place
        <> ".query is \""
        <> other
        <> "\"; a check asks \"definition\" or \"references\"",
      )
  }
}

/// Extracts an optional fixture relative file path for an LSP check.
fn optional_path(
  fields: Dict(String, tom.Toml),
  place: String,
) -> Result(Option(String), String) {
  // Extract and validate the path field if present in the table.
  case dict.get(fields, "path") {
    Error(Nil) -> Ok(None)
    Ok(_present) -> {
      use written <- result.try(required(fields, place, "path"))
      relative_path(place <> ".path", written, "the fixture")
      |> result.map(Some)
    }
  }
}

/// Extracts an optional 1-based line number for an LSP check.
fn optional_line(
  fields: Dict(String, tom.Toml),
  place: String,
) -> Result(Option(Int), String) {
  case dict.get(fields, "line") {
    Error(Nil) -> Ok(None)
    Ok(tom.Int(line)) if line >= 1 -> Ok(Some(line))
    Ok(tom.Int(line)) ->
      Error(
        place <> ".line is " <> int.to_string(line) <> "; lines count from 1",
      )
    Ok(_other) -> Error(place <> ".line must be a whole number")
  }
}

/// Decodes and validates the list of expected path:line sites in an LSP check.
///
/// The answer is compared with `expect` as a set, and an empty set is what
/// a server that answers nothing produces, so an empty `expect` would pass
/// against a server that is not running.
fn sites_of(
  fields: Dict(String, tom.Toml),
  place: String,
) -> Result(List(Site), String) {
  use written <- result.try(string_list(fields, place, "expect"))

  // Require at least one expected site entry.
  use Nil <- result.try(case written {
    [] -> Error(place <> ".expect must list at least one path:line site")
    [_, ..] -> Ok(Nil)
  })

  list.try_map(written, fn(site) { site_of(place <> ".expect", site) })
}

/// Parses a path:line string into a Site record, splitting at the last colon.
///
/// `path:line`, split at the last colon so that the line is always the
/// final field. The path meets the same rule a check's `path` does.
fn site_of(at: String, written: String) -> Result(Site, String) {
  let malformed =
    at
    <> " entry \""
    <> written
    <> "\" is not a path:line site, such as \"util/util.go:3\""
  use #(path, line_text) <- result.try(
    last_colon(written) |> result.replace_error(malformed),
  )
  use line <- result.try(
    int.parse(line_text) |> result.replace_error(malformed),
  )

  // Enforce positive 1-based line numbers.
  use Nil <- result.try(case line >= 1 {
    True -> Ok(Nil)
    False -> Error(at <> " entry \"" <> written <> "\" has a line below 1")
  })

  use path <- result.try(relative_path(at <> " path", path, "the fixture"))
  Ok(Site(path:, line:))
}

/// Splits a string at its last colon separator.
fn last_colon(written: String) -> Result(#(String, String), Nil) {
  case list.reverse(string.split(written, ":")) {
    [line, first, ..rest] ->
      Ok(#(string.join(list.reverse([first, ..rest]), ":"), line))
    [_whole] | [] -> Error(Nil)
  }
}

/// Validates that a path is relative with no empty, dot, or dot-dot components.
///
/// A path inside the extension's tree or its fixture: relative, and with
/// no empty, `.` or `..` component. `..` would reach outside the directory
/// the path is judged against; the other two are spellings a server never
/// answers with, so a site written that way could never match.
fn relative_path(
  at: String,
  written: String,
  within: String,
) -> Result(String, String) {
  let odd = fn(component) {
    component == "" || component == "." || component == ".."
  }

  // Check for leading slashes and illegitimate path components.
  case
    string.starts_with(written, "/"),
    list.any(path_segments.split(written), odd)
  {
    True, _ ->
      Error(
        at
        <> " is \""
        <> written
        <> "\", which is absolute; name a path relative to "
        <> within,
      )
    False, True ->
      Error(
        at
        <> " is \""
        <> written
        <> "\", which has an empty, . or .. component; name a path inside "
        <> within,
      )
    False, False -> Ok(written)
  }
}

/// Whether `name` is a legal extension, tool or module-segment name:
/// `[a-z][a-z0-9_]*`.
///
/// The grammar is ASCII by construction, which is what makes a byte
/// comparison against it sufficient — the same argument
/// `codemode/vet/policy` makes about module names, and for the same
/// reason: a Cyrillic lookalike is not a normalization variant of a Latin
/// letter, so a grammar gate closes what normalization cannot.
///
/// ## Examples
///
/// ```gleam
/// assert manifest.is_legal_name("web_search")
/// assert !manifest.is_legal_name("Web-Search")
/// ```
///
pub fn is_legal_name(name: String) -> Bool {
  case string.to_utf_codepoints(name) {
    [] -> False
    [first, ..rest] ->
      lowercase(first) && list.all(rest, fn(point) { name_byte(point) })
  }
}

/// Whether `name` is a legal environment-variable name for a secret
/// binding: `[A-Z_][A-Z0-9_]*`.
///
/// ## Examples
///
/// ```gleam
/// assert manifest.is_legal_env("BRAVE_API_KEY")
/// assert !manifest.is_legal_env("brave")
/// ```
///
pub fn is_legal_env(name: String) -> Bool {
  case string.to_utf_codepoints(name) {
    [] -> False
    [first, ..rest] ->
      { uppercase(first) || underscore(first) }
      && list.all(rest, fn(point) { env_byte(point) })
  }
}

/// Decodes and validates all [[tool]] table declarations in the manifest.
fn tools_of(
  document: Dict(String, tom.Toml),
  surroundings: Surroundings,
) -> Result(List(Tool), String) {
  use entries <- result.try(array_of_tables(document, "tool"))

  // Require at least one tool declaration.
  use Nil <- result.try(case entries {
    [] -> Error("an extension registers at least one [[tool]]")
    [_, ..] -> Ok(Nil)
  })

  use tools <- result.try(
    list.try_map(entries, fn(fields) { tool_of(fields, surroundings) }),
  )
  unique(list.map(tools, fn(tool) { tool.name }), "[[tool]] name")
  |> result.replace(tools)
}

/// Decodes and validates a single [[tool]] table declaration.
fn tool_of(
  fields: Dict(String, tom.Toml),
  surroundings: Surroundings,
) -> Result(Tool, String) {
  use Nil <- result.try(known_keys(
    dict.keys(fields),
    [
      "name", "description", "prompt_snippet", "parameters", "entry",
      "timeout_ms",
    ],
    "[[tool]]",
  ))
  use name <- result.try(name_field(fields, "[[tool]]", "name"))
  let place = "[[tool]] " <> name
  use description <- result.try(required(fields, place, "description"))
  use prompt_snippet <- result.try(required(fields, place, "prompt_snippet"))
  use parameters <- result.try(required(fields, place, "parameters"))
  use Nil <- result.try(schema_exists(parameters, place, surroundings))
  use entry <- result.try(required(fields, place, "entry"))
  use Nil <- result.try(module_exists(entry, place, surroundings))
  use timeout_ms <- result.try(positive_int(fields, place, "timeout_ms"))
  Ok(Tool(
    name:,
    description:,
    prompt_snippet:,
    parameters:,
    entry:,
    timeout_ms:,
  ))
}

/// Validates that a tool's JSON schema file exists in schemas/ and is valid JSON.
///
/// The schema is rendered to the model verbatim, so a path that resolves
/// to nothing would put an extension in the registry with no arguments the
/// model could ever get right. Checked here, once, rather than at every
/// dispatch.
fn schema_exists(
  path: String,
  place: String,
  surroundings: Surroundings,
) -> Result(Nil, String) {
  // Ensure schema path sits under schemas/ and does not escape with dot-dot.
  use Nil <- result.try(
    case
      string.starts_with(path, schema_directory) && !string.contains(path, "..")
    {
      True -> Ok(Nil)
      False ->
        Error(place <> ".parameters must be a path under " <> schema_directory)
    },
  )

  use text <- result.try(
    list.key_find(surroundings.files, path)
    |> result.map_error(fn(_nil) {
      place <> ".parameters names " <> path <> ", which the tree does not hold"
    }),
  )

  // The schema is rendered to the provider verbatim on every request, so
  // one that does not parse is a tool the model can never call correctly.
  // Parsed here rather than merely looked at: a brace check would pass
  // text the provider then rejects.
  json.parse(from: text, using: decode.dynamic)
  |> result.replace(Nil)
  |> result.map_error(fn(_error) {
    place <> ".parameters names " <> path <> ", which is not valid JSON"
  })
}

/// Verifies that a tool's entry module exists among authored package source modules.
fn module_exists(
  entry: String,
  place: String,
  surroundings: Surroundings,
) -> Result(Nil, String) {
  case list.contains(surroundings.modules, entry) {
    True -> Ok(Nil)
    False ->
      Error(
        place
        <> ".entry names the module "
        <> entry
        <> ", which src/ does not hold",
      )
  }
}

/// Decodes all [[hook]] table declarations from the manifest.
fn hooks_of(
  document: Dict(String, tom.Toml),
  surroundings: Surroundings,
) -> Result(List(Hook), String) {
  use entries <- result.try(array_of_tables(document, "hook"))
  list.try_map(entries, fn(fields) { hook_of(fields, surroundings) })
}

/// Decodes and validates a single [[hook]] table declaration.
fn hook_of(
  fields: Dict(String, tom.Toml),
  surroundings: Surroundings,
) -> Result(Hook, String) {
  use Nil <- result.try(known_keys(
    dict.keys(fields),
    ["event", "entry"],
    "[[hook]]",
  ))
  use event <- result.try(required(fields, "[[hook]]", "event"))

  // Ensure the hook event name is recognized.
  use Nil <- result.try(case list.contains(hook_events, event) {
    True -> Ok(Nil)
    False ->
      Error(
        "[[hook]].event is "
        <> event
        <> ", which is not one of "
        <> string.join(hook_events, ", "),
      )
  })

  use entry <- result.try(required(fields, "[[hook]] " <> event, "entry"))
  use Nil <- result.try(module_exists(entry, "[[hook]] " <> event, surroundings))
  Ok(Hook(event:, entry:))
}

/// Decodes the [net] table from the manifest if present.
fn net_of(document: Dict(String, tom.Toml)) -> Result(Net, String) {
  case dict.get(document, "net") {
    Error(Nil) -> Ok(no_net())
    Ok(tom.Table(fields)) | Ok(tom.InlineTable(fields)) -> net_fields(fields)
    Ok(_other) -> Error("[net] must be a table")
  }
}

/// Decodes and validates the fields of the [net] network policy table.
fn net_fields(fields: Dict(String, tom.Toml)) -> Result(Net, String) {
  use Nil <- result.try(known_keys(
    dict.keys(fields),
    ["hosts", "methods", "max_response_bytes", "requests_per_call", "secret"],
    "[net]",
  ))
  use hosts <- result.try(string_list(fields, "[net]", "hosts"))
  use Nil <- result.try(unique(hosts, "[net].hosts entry"))
  use methods <- result.try(string_list(fields, "[net]", "methods"))
  use Nil <- result.try(known_methods(methods))
  use max_response_bytes <- result.try(positive_int(
    fields,
    "[net]",
    "max_response_bytes",
  ))
  use requests_per_call <- result.try(positive_int(
    fields,
    "[net]",
    "requests_per_call",
  ))
  use secrets <- result.try(secrets_of(fields, hosts))
  Ok(Net(hosts:, methods:, max_response_bytes:, requests_per_call:, secrets:))
}

/// Validates that declared HTTP methods are recognized by the egress broker.
///
/// A method `broker/egress` cannot name is refused here rather than
/// dropped later. Dropping narrows, which is the safe direction, but it
/// narrows *silently*: the policy would permit nothing while the record
/// and the boot log both went on quoting the list the author wrote.
fn known_methods(methods: List(String)) -> Result(Nil, String) {
  case list.filter(methods, fn(name) { !list.contains(http_methods, name) }) {
    [] -> Ok(Nil)
    unknown ->
      Error(
        "[net].methods names "
        <> string.join(list.sort(unknown, string.compare), ", ")
        <> ", which is not an HTTP method this client can send; it sends "
        <> string.join(http_methods, ", "),
      )
  }
}

/// Decodes all [[net.secret]] environment variable bindings for network requests.
fn secrets_of(
  fields: Dict(String, tom.Toml),
  hosts: List(String),
) -> Result(List(Secret), String) {
  use entries <- result.try(array_of_tables(fields, "secret"))
  list.try_map(entries, fn(entry) { secret_of(entry, hosts) })
}

/// Decodes and validates a single [[net.secret]] binding table.
fn secret_of(
  fields: Dict(String, tom.Toml),
  hosts: List(String),
) -> Result(Secret, String) {
  use Nil <- result.try(known_keys(
    dict.keys(fields),
    ["env", "host", "header"],
    "[[net.secret]]",
  ))
  use env <- result.try(required(fields, "[[net.secret]]", "env"))

  // Enforce legal environment variable naming grammar.
  use Nil <- result.try(case is_legal_env(env) {
    True -> Ok(Nil)
    False ->
      Error(
        "[[net.secret]].env is "
        <> env
        <> ", which is not an environment variable name ([A-Z_][A-Z0-9_]*)",
      )
  })

  use host <- result.try(required(fields, "[[net.secret]] " <> env, "host"))

  // A binding for a host the policy does not reach is a key that could
  // only ever be sent somewhere the allowlist forbids, so it is a
  // contradiction rather than dead configuration.
  use Nil <- result.try(case list.contains(hosts, host) {
    True -> Ok(Nil)
    False ->
      Error(
        "[[net.secret]] "
        <> env
        <> " binds the host "
        <> host
        <> ", which is not in [net].hosts",
      )
  })

  use header <- result.try(required(fields, "[[net.secret]] " <> env, "header"))
  Ok(Secret(env:, host:, header:))
}

// --- field readers ---------------------------------------------------------

/// Decodes the tier string field from [extension].
fn tier_field(fields: Dict(String, tom.Toml)) -> Result(Tier, String) {
  use tier <- result.try(required(fields, "[extension]", "tier"))

  // Map tier name to domain type variant.
  case tier {
    "jailed" -> Ok(Jailed)
    "profile" -> Ok(Profile)
    other ->
      Error(
        "[extension].tier is \""
        <> other
        <> "\", which is not yet installable; this server installs \""
        <> jailed_tier
        <> "\" and \""
        <> profile_tier
        <> "\"",
      )
  }
}

/// Decodes and validates a required identifier name field.
fn name_field(
  fields: Dict(String, tom.Toml),
  place: String,
  key: String,
) -> Result(String, String) {
  use name <- result.try(required(fields, place, key))

  // Verify that the identifier matches legal extension/tool name grammar.
  case is_legal_name(name) {
    True -> Ok(name)
    False ->
      Error(
        place
        <> "."
        <> key
        <> " is \""
        <> name
        <> "\", which is not [a-z][a-z0-9_]*",
      )
  }
}

/// Decodes a required non-empty string field from a TOML table.
fn required(
  fields: Dict(String, tom.Toml),
  place: String,
  key: String,
) -> Result(String, String) {
  case dict.get(fields, key) {
    Ok(tom.String(value)) ->
      case value {
        "" -> Error(place <> "." <> key <> " must not be empty")
        _ -> Ok(value)
      }
    Ok(_other) -> Error(place <> "." <> key <> " must be a string")
    Error(Nil) -> Error(place <> " needs a " <> key)
  }
}

/// Decodes a positive integer field from a TOML table.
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
    Ok(_other) -> Error(place <> "." <> key <> " must be a whole number")
    Error(Nil) -> Error(place <> " needs a " <> key)
  }
}

/// Decodes an array of non-empty strings from a TOML table.
fn string_list(
  fields: Dict(String, tom.Toml),
  place: String,
  key: String,
) -> Result(List(String), String) {
  case dict.get(fields, key) {
    Ok(tom.Array(values)) ->
      list.try_map(values, fn(value) {
        case value {
          tom.String(text) if text != "" -> Ok(text)
          _other ->
            Error(
              place <> "." <> key <> " holds a non-empty string in each slot",
            )
        }
      })
    Ok(_other) -> Error(place <> "." <> key <> " must be an array of strings")
    Error(Nil) -> Error(place <> " needs a " <> key)
  }
}

/// Decodes an array of tables from either an ArrayOfTables or Array of Table values.
///
/// `[[x]]` reaches `tom` as an `ArrayOfTables`; the same table written
/// inline reaches it as an `Array` of tables. Both are the author writing
/// a list of tables, so both are read.
fn array_of_tables(
  document: Dict(String, tom.Toml),
  key: String,
) -> Result(List(Dict(String, tom.Toml)), String) {
  case dict.get(document, key) {
    Error(Nil) -> Ok([])
    Ok(tom.ArrayOfTables(entries)) -> Ok(entries)
    Ok(tom.Array(values)) ->
      list.try_map(values, fn(value) {
        case value {
          tom.Table(fields) | tom.InlineTable(fields) -> Ok(fields)
          _other -> Error("[[" <> key <> "]] must be a table")
        }
      })
    Ok(_other) -> Error("[[" <> key <> "]] must be a list of tables")
  }
}

/// Extracts a named table from a document, erroring if absent or not a table.
fn table(
  document: Dict(String, tom.Toml),
  key: String,
) -> Result(Dict(String, tom.Toml), String) {
  case dict.get(document, key) {
    Ok(tom.Table(fields)) | Ok(tom.InlineTable(fields)) -> Ok(fields)
    Ok(_other) -> Error("[" <> key <> "] must be a table")
    Error(Nil) -> Error("the manifest needs a [" <> key <> "] table")
  }
}

/// Verifies that all present keys belong to the allowed set for this section.
fn known_keys(
  present: List(String),
  allowed: List(String),
  place: String,
) -> Result(Nil, String) {
  case list.filter(present, fn(key) { !list.contains(allowed, key) }) {
    [] -> Ok(Nil)
    unknown ->
      Error(
        place
        <> " does not take "
        <> string.join(list.sort(unknown, string.compare), ", ")
        <> "; it takes "
        <> string.join(allowed, ", "),
      )
  }
}

fn unique(names: List(String), what: String) -> Result(Nil, String) {
  case list.length(list.unique(names)) == list.length(names) {
    True -> Ok(Nil)
    False -> Error("every " <> what <> " must be distinct")
  }
}

/// Formats a TOML parse error into a readable diagnostic sentence.
fn parse_reason(error: tom.ParseError) -> String {
  case error {
    tom.Unexpected(got:, expected:) ->
      "extension.toml is not valid toml: expected "
      <> expected
      <> ", got `"
      <> got
      <> "`"
    tom.KeyAlreadyInUse(key:) ->
      "extension.toml is not valid toml: the key "
      <> string.join(key, ".")
      <> " appears twice"
  }
}

// --- the two grammars ------------------------------------------------------

fn lowercase(point: UtfCodepoint) -> Bool {
  let value = string.utf_codepoint_to_int(point)
  value >= 0x61 && value <= 0x7A
}

fn uppercase(point: UtfCodepoint) -> Bool {
  let value = string.utf_codepoint_to_int(point)
  value >= 0x41 && value <= 0x5A
}

fn digit(point: UtfCodepoint) -> Bool {
  let value = string.utf_codepoint_to_int(point)
  value >= 0x30 && value <= 0x39
}

fn underscore(point: UtfCodepoint) -> Bool {
  string.utf_codepoint_to_int(point) == 0x5F
}

fn name_byte(point: UtfCodepoint) -> Bool {
  lowercase(point) || digit(point) || underscore(point)
}

fn env_byte(point: UtfCodepoint) -> Bool {
  uppercase(point) || digit(point) || underscore(point)
}
