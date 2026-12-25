//// Jev at daemon startup: whether anything uses it, where the key comes from
//// and which model the settings name.
////
//// The shared client (`client/jev`) is built once, here, so every caller reads
//// one key and one meter. Startup does not contact the service, and does not
//// run a `[secrets]` command for the key, unless a feature that uses Jev is
//// turned on. Nothing that is turned off sends a request or prompts a person,
//// whatever keys the daemon holds. No question settled here may stop the daemon
//// from starting.
////
//// ## Whether anything uses Jev
////
//// `demand_of` answers with a `Demand`: `Idle`, or `Wanted` with the features
//// that use it. Today the one feature is `ProjectRouting`, which is `[project]
//// router = "jev"`. A feature that is added later adds a `Feature` here and
//// nothing else in this module changes.
////
//// ## The key
////
//// The variable `[jev] api_key_env` names is looked up the way a model's or an
//// MCP server's key is. A `[secrets]` entry of that name runs its host command,
//// under `secrets.default_timeout_ms`, and its output is the key; with no such
//// entry, or when the command fails, the daemon's own environment answers. A
//// `[secrets]` value therefore wins over the environment, as it does
//// everywhere else. Only the one entry the setting names is run, so starting
//// the daemon does not invoke a helper for a credential Jev does not use. A
//// failed command is one warned line and the environment is tried, because a
//// signed-out vault must not stop a daemon that has the key exported.
////
//// The key is resolved by `client/jev_key`, once, at the first use, and the
//// answer is kept until the daemon restarts, "no key" included: a password
//// manager that was locked when the lookup ran is read again only after a
//// restart. When a
//// feature is wanted that use is startup. When none is, the key is not read
//// until a caller needs it, as `projects.verdict` with `router` `jev` does on a
//// daemon that routes with the model, and that caller waits for the one
//// resolution and not for startup. A `[secrets]` table that does not parse is a
//// warned line and no `[secrets]` entry, so the environment still answers; the
//// table is not a reason to refuse to start, since nothing else at startup reads
//// it.
////
//// ## A local service
////
//// With `[jev] service = "local"` no key is looked up, by any use: the client
//// has no place for one, no holder is started and no `[secrets]` command runs.
//// Startup does not check that the service is up. One that is not answers each
//// trigger with `unavailable`, and the model router decides.
////
//// ## The model
////
//// Startup does not ask the service which model `[jev] model` names. A version
//// id such as `jev-1.14.0` is that model. An alias such as `jev-latest` moves
//// with each Jev release, and nothing available at startup says what it points
//// at, so it is not guessed. Each answer to a request names the model that
//// gave it (`Evaluation.model`), and the router pin follows that. A router pin
//// that names an alias demotes every `auto` rule to `observe` when Jev's release
//// changes it, so a daemon that routes with Jev, holds an alias and starts a
//// rule in `auto` is told so.
////
//// ## Flow
////
//// `boot` → `demand_of` → `jev_key.ask` → `log_report`
////
//// 1. `boot` starts the meter and the key's holder and builds the client.
//// 2. `demand_of` says whether any feature uses Jev.
//// 3. When one does, `jev_key.ask` resolves the key now, so the report can say
////    whether there is one. Nothing is sent to the service.
//// 4. `log_report` writes the report as log lines. No step can fail the start:
////    every failure is a field of the report or a warned line.

import client/jev as transport
import client/jev_key
import client/jev_meter
import client/jev_settings
import client/project_settings
import client/secrets
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import host/bootstrap
import project/model
import telemetry/field
import telemetry/log.{type Logger}

/// What startup reaches the world through, so a test supplies a scripted
/// command, a fixed environment and a fetch that touches no network.
pub type Seams {
  Seams(
    /// Runs a `[secrets]` command.
    run: secrets.Runner,
    /// Reads the daemon's environment.
    getenv: fn(String) -> Result(String, Nil),
    /// Carries a request to whichever service is in force.
    fetch: transport.Fetch,
  )
}

/// The seams a running daemon uses.
///
/// ## Examples
///
/// ```gleam
/// // jev_boot.production().getenv("JEV_API_KEY")
/// ```
pub fn production() -> Seams {
  Seams(
    run: secrets.host_runner(),
    getenv: bootstrap.getenv,
    fetch: transport.over_network,
  )
}

/// A feature that sends requests to Jev.
pub type Feature {
  /// `[project] router = "jev"`: new triggers are decided by Jev first.
  ProjectRouting
}

/// Whether any feature uses Jev. It is a type and not a flag so that the
/// features are named in the report and a new one is added as a variant.
pub type Demand {
  /// No feature uses Jev, so startup sends nothing and reads no key.
  Idle

  /// These features use Jev.
  Wanted(features: List(Feature))
}

/// Whether startup found a key. The key itself is never in a report.
pub type KeyState {
  /// The key was not read, because no feature uses Jev. A later use reads it.
  KeyUnread

  /// A key was found, in a `[secrets]` command's output or in the environment.
  KeyHeld

  /// No key was found. Jev is not asked, and every use says `NoKey`.
  KeyAbsent

  /// The service is a local one, which takes no key, so none is looked up.
  KeyUnneeded
}

/// How the router would be affected by the model's name.
pub type Naming {
  /// A version id: the answer will always name this model.
  Version

  /// A name that moves with Jev's releases.
  Alias
}

/// What startup found, for the log and for a test.
pub type Report {
  Report(
    /// Which features use Jev.
    demand: Demand,
    /// Whether a key was found.
    key: KeyState,
    /// The model named by the settings.
    model: String,
    /// Whether that name is a version or an alias.
    naming: Naming,
    /// Who decides a trigger first.
    routing: project_settings.Router,
    /// How many project rules start in `auto`.
    auto_rules: Int,
  )
}

/// Starts the meter and the key's holder, builds the client and, when a feature
/// uses Jev, resolves the key. Nothing here sends a request, and nothing can
/// fail the start: a meter that does not start leaves the client uncounted.
///
/// `entries` is the `[secrets]` table as parsed, or the reason it did not
/// parse. It is read only when the key is, so a table that is wrong costs a
/// daemon that uses no Jev nothing.
///
/// ## Examples
///
/// ```gleam
/// // let #(client, report) = jev_boot.boot(settings, entries, projects, jev_boot.production(), logger)
/// ```
pub fn boot(
  settings: jev_settings.Settings,
  entries: Result(List(secrets.Entry), String),
  projects: project_settings.Settings,
  seams: Seams,
  logger: Logger,
) -> #(transport.Client, Report) {
  let demand = demand_of(projects)

  // Only the hosted service takes a key, so only it has one looked up.
  let #(client, key) = case settings.service {
    jev_settings.Local(port:) -> #(
      transport.local_with(port, settings.timeout_ms, seams.fetch),
      KeyUnneeded,
    )
    jev_settings.Hosted -> hosted(settings, entries, demand, seams, logger)
  }

  // The owner runs a local model, so its name does not move under a verdict
  // the way an alias of the hosted service does.
  let naming = case settings.service {
    jev_settings.Hosted -> naming_of(settings.model)
    jev_settings.Local(_) -> Version
  }

  #(
    counted(client),
    Report(
      demand:,
      key:,
      model: settings.model,
      naming:,
      routing: projects.router,
      auto_rules: list.count(projects.sources.rules, fn(rule) {
        rule.mode == model.Auto
      }),
    ),
  )
}

/// The client of the hosted service, with a holder for its key, and what is
/// known of the key.
fn hosted(
  settings: jev_settings.Settings,
  entries: Result(List(secrets.Entry), String),
  demand: Demand,
  seams: Seams,
  logger: Logger,
) -> #(transport.Client, KeyState) {
  let base = transport.client_with(None, settings.timeout_ms, seams.fetch)
  let held =
    jev_key.start(
      fn() { found(settings, entries, seams, logger) },
      within: lookup_bound_ms,
    )

  // A holder that did not start leaves the client without a key.
  let keyed = case held {
    Ok(holder) -> transport.keyed_by(base, holder, key_wait_ms)
    Error(_) -> base
  }

  // A feature that uses Jev resolves the key now, and nothing else does.
  let key = case demand, held {
    Wanted(_), Ok(holder) -> jev_key.ask(holder, key_wait_ms)
    _, _ -> None
  }

  #(keyed, key_state(demand, key))
}

/// How long a use waits for the key's holder: the longest a `[secrets]` command
/// may run, and two seconds to answer.
const key_wait_ms = 12_000

/// How long the lookup itself may run: the longest a `[secrets]` command may
/// run, and one second more.
const lookup_bound_ms = 11_000

/// The features that use Jev under these project settings.
///
/// ## Examples
///
/// ```gleam
/// assert jev_boot.demand_of(project_settings.defaults) == jev_boot.Idle
/// ```
pub fn demand_of(projects: project_settings.Settings) -> Demand {
  case projects.router {
    project_settings.JevRouter -> Wanted([ProjectRouting])
    project_settings.ModelRouter -> Idle
  }
}

/// The key as the holder keeps it: resolved from `[secrets]` and the
/// environment, with a failed command or a table that did not parse a warned
/// line. It runs at most once, in the holder.
fn found(
  settings: jev_settings.Settings,
  entries: Result(List(secrets.Entry), String),
  seams: Seams,
  logger: Logger,
) -> jev_key.Key {
  // A table that did not parse gives no entry, and the environment answers.
  let rows = case entries {
    Ok(rows) -> rows
    Error(reason) -> {
      log.warn(logger, "jev.secrets_table_invalid", [
        field.text(key: "reason", value: reason),
      ])
      []
    }
  }

  let #(found, failure) = resolve_key(settings, rows, seams)

  // The failed command is named, with its exit status and never its output.
  case failure {
    Some(failed) ->
      log.warn(logger, "jev.secret_unresolved", [
        field.ident(key: "name", value: failed.name),
        field.text(key: "reason", value: failed.reason),
      ])
    None -> Nil
  }

  // Where the key came from is said once, when it is resolved, and never what
  // it is.
  case found {
    Some(#(secret, source)) -> {
      log.info(logger, "jev.key_resolved", [
        field.text(key: "source", value: source_word(source)),
      ])
      Some(fn() { secret })
    }
    None -> None
  }
}

/// A key's source as a log word.
fn source_word(source: Source) -> String {
  case source {
    FromSecrets -> "secrets"
    FromEnvironment -> "environment"
  }
}

/// A client with a meter, or the client as it is when the meter will not start.
fn counted(client: transport.Client) -> transport.Client {
  case jev_meter.start() {
    Ok(meter) -> transport.metered(client, meter)
    Error(_) -> client
  }
}

/// Where a resolved key came from. It is a fact for the log, and the key is
/// never part of it.
pub type Source {
  /// The output of the `[secrets]` command for the variable.
  FromSecrets

  /// The daemon's own environment.
  FromEnvironment
}

/// The key the settings name, where it came from, and the failure of its
/// `[secrets]` command, if any. A value the command printed wins over the
/// environment.
///
/// A command that fails, prints nothing, or prints only whitespace has not
/// produced a credential. It is reported as a failure, and the environment then
/// answers, which is what `secrets.store` does for a session when
/// `secrets.resolve` records a failure: the entry is absent from the resolved
/// pairs and the base store answers. `secrets.resolve` already refuses empty
/// output. It does not refuse whitespace, which a session would hold as the
/// credential, so this refuses it here for Jev and a model's key is unchanged.
///
/// ## Examples
///
/// ```gleam
/// // jev_boot.resolve_key(settings, entries, seams)
/// //   == #(Some(#("k", jev_boot.FromSecrets)), None)
/// ```
pub fn resolve_key(
  settings: jev_settings.Settings,
  entries: List(secrets.Entry),
  seams: Seams,
) -> #(Option(#(String, Source)), Option(secrets.Failure)) {
  let named =
    list.filter(entries, fn(entry) { entry.name == settings.api_key_env })
  let #(resolved, failures) =
    secrets.resolve(
      named,
      running: seams.run,
      within: secrets.default_timeout_ms,
    )

  // A value that is only whitespace is a failed secret and not a key.
  let #(blank, printed) =
    list.partition(resolved, fn(pair) { string.trim(pair.1) == "" })
  let blanks =
    list.map(blank, fn(pair) {
      secrets.Failure(pair.0, "the command printed only whitespace")
    })
  let failure = list.first(list.append(failures, blanks)) |> option.from_result

  // What the command printed answers first, and the environment answers when
  // it printed nothing usable.
  case list.key_find(printed, settings.api_key_env) {
    Ok(value) -> #(Some(#(string.trim(value), FromSecrets)), failure)
    Error(Nil) -> #(
      transport.key_from(settings, seams.getenv)
        |> option.map(fn(value) { #(value, FromEnvironment) }),
      failure,
    )
  }
}

/// A key's presence as a report word.
fn key_state(demand: Demand, key: jev_key.Key) -> KeyState {
  case demand, key {
    Idle, _ -> KeyUnread
    Wanted(_), Some(_) -> KeyHeld
    Wanted(_), None -> KeyAbsent
  }
}

/// Whether a model name is a version id or an alias. A version id is `jev-`
/// followed by a digit, as `jev-1.14.0` is, and anything else, `jev-latest`
/// included, is taken to move.
///
/// ## Examples
///
/// ```gleam
/// assert jev_boot.naming_of("jev-1.14.0") == jev_boot.Version
/// assert jev_boot.naming_of("jev-latest") == jev_boot.Alias
/// ```
pub fn naming_of(model: String) -> Naming {
  case string.starts_with(model, "jev-"), versioned(model) {
    True, True -> Version
    _, _ -> Alias
  }
}

/// Whether the character after `jev-` is a digit.
fn versioned(model: String) -> Bool {
  case string.to_graphemes(string.drop_start(model, 4)) {
    [first, ..] -> string.contains("0123456789", first)
    [] -> False
  }
}

/// Writes what startup found: every shortfall, and an alias that an `auto` rule
/// rests on, is a `warn`.
///
/// ## Examples
///
/// ```gleam
/// // jev_boot.log_report(logger, settings, report)
/// ```
pub fn log_report(
  logger: Logger,
  settings: jev_settings.Settings,
  report: Report,
) -> Nil {
  log_alias_with_auto(logger, report)
  log_no_key(logger, settings, report)
}

/// The warning for an alias under an `auto` rule.
fn log_alias_with_auto(logger: Logger, report: Report) -> Nil {
  case report.routing, report.naming, report.auto_rules {
    project_settings.JevRouter, Alias, rules if rules > 0 ->
      log.warn(logger, "jev.alias_with_auto_rules", [
        field.text(key: "model", value: report.model),
        field.text(
          key: "note",
          value: "each answer reports the model that gave it",
        ),
        field.count("auto_rules", rules),
      ])
    _, _, _ -> Nil
  }
}

/// The warning for a daemon told to route with Jev and given no key, which falls
/// back for every candidate. That is not a boot failure, but the owner should
/// read why.
fn log_no_key(
  logger: Logger,
  settings: jev_settings.Settings,
  report: Report,
) -> Nil {
  case report.routing, report.key {
    project_settings.JevRouter, KeyAbsent ->
      log.warn(logger, "project.jev_no_key", [
        field.text(key: "variable", value: settings.api_key_env),
      ])
    _, _ -> Nil
  }
}
