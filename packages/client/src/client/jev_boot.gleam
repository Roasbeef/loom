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
//// The key is resolved by `client/jev_key`, once, at the first use. When a
//// feature is wanted that use is startup. When none is, the key is not read
//// until a caller needs it, as `projects.verdict` with `router` `jev` does on a
//// daemon that routes with the model, and that caller waits for the one
//// resolution and not for startup. A `[secrets]` table that does not parse is a
//// warned line and no `[secrets]` entry, so the environment still answers; the
//// table is not a reason to refuse to start, since nothing else at startup reads
//// it.
////
//// ## The model
////
//// When a feature is wanted and a key is present the daemon reads the model
//// catalogue once, under the smaller of the settings' bound and
//// `secrets.default_timeout_ms`, and reports the model `[jev] model` names. A
//// version id such as `jev-1.14.0` is pinned and needs no resolution. An alias
//// such as `jev-latest` moves with each Jev release. The catalogue does not say
//// what an alias points at, so the report infers it: when exactly one version
//// id in the catalogue shares the alias's release date, that is what the alias
//// resolves to. When none or several do, the report says the resolution is
//// unknown. The answer to a request names the model that actually answered, and
//// the router pin follows that, so the boot-time line is a warning in advance
//// and not a guarantee. When nothing uses Jev the report says the model was not
//// checked because no feature uses Jev, which is not a failure.
////
//// A router pin that names an alias demotes every `auto` rule to `observe` when
//// Jev's release changes it, so a daemon that routes with Jev, holds an alias
//// and starts a rule in `auto` is told so.
////
//// ## Flow
////
//// `boot` → `demand_of` → `jev_key.ask` → `survey` → `log_report`
////
//// 1. `boot` starts the meter and the key's holder and builds the client.
//// 2. `demand_of` says whether any feature uses Jev.
//// 3. When one does, `jev_key.ask` resolves the key now, and `survey` reads the
////    catalogue and says what it makes of the model.
//// 4. `log_report` writes the report as log lines. No step can fail the start:
////    every failure is a field of the report or a warned line.

import client/jev as transport
import client/jev_key
import client/jev_meter
import client/jev_settings
import client/project_settings
import client/secrets
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import host/bootstrap
import jevelin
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
    /// Builds a client from a key and a bound in milliseconds.
    client: fn(Option(String), Int) -> transport.Client,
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
    client: transport.client,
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
}

/// How the router would be affected by the model's name.
pub type Naming {
  /// A version id: the answer will always name this model.
  Version

  /// A name that moves with Jev's releases.
  Alias
}

/// What startup learned about the model `[jev] model` names.
pub type Model {
  /// No request was made, because no feature uses Jev.
  NotWanted

  /// No request was made, because there was no key.
  Unchecked

  /// The catalogue could not be read, for this reason.
  Unreadable(failure: transport.Failure)

  /// The model is a version id, which resolves to itself.
  Pinned(name: String)

  /// The alias shares its release date with exactly one version id.
  Resolved(alias: String, to: String)

  /// The alias is not in the catalogue, or its release date does not single out
  /// one version.
  Unresolved(alias: String)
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
    /// What the catalogue says of it.
    resolution: Model,
    /// Who decides a trigger first.
    routing: project_settings.Router,
    /// How many project rules start in `auto`.
    auto_rules: Int,
  )
}

/// Starts the meter and the key's holder, builds the client and, when a feature
/// uses Jev, resolves the key and surveys the model. Nothing here can fail the
/// start: a meter that does not start leaves the client uncounted, and an
/// unreadable catalogue is a field of the report.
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
  let base = seams.client(None, settings.timeout_ms)
  let held = jev_key.start(fn() { found(settings, entries, seams, logger) })
  let keyed = case held {
    Ok(holder) -> transport.keyed_by(base, holder, key_wait_ms)
    Error(_) -> base
  }

  // A feature that uses Jev resolves the key now, and nothing else does.
  let key = case demand, held {
    Wanted(_), Ok(holder) ->
      jev_key.ask(holder, key_wait_ms)
      |> option.map(fn(reveal) { reveal() })
    _, _ -> None
  }
  let naming = naming_of(settings.model)

  #(
    counted(keyed),
    Report(
      demand:,
      key: key_state(demand, key),
      model: settings.model,
      naming:,
      resolution: survey(settings, demand, key, naming, seams),
      routing: projects.router,
      auto_rules: list.count(projects.sources.rules, fn(rule) {
        rule.mode == model.Auto
      }),
    ),
  )
}

/// How long a use waits for the key's holder: the longest a `[secrets]` command
/// may run, and two seconds to answer.
const key_wait_ms = 12_000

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
  let #(key, failure) = resolve_key(settings, rows, seams)

  // The failed command is named, with its exit status and never its output.
  case failure {
    Some(failed) ->
      log.warn(logger, "jev.secret_unresolved", [
        field.ident(key: "name", value: failed.name),
        field.text(key: "reason", value: failed.reason),
      ])
    None -> Nil
  }
  option.map(key, fn(secret) { fn() { secret } })
}

/// A client with a meter, or the client as it is when the meter will not start.
fn counted(client: transport.Client) -> transport.Client {
  case jev_meter.start() {
    Ok(meter) -> transport.metered(client, meter)
    Error(_) -> client
  }
}

/// The key the settings name and the failure of its `[secrets]` command, if
/// any. A resolved value wins over the environment.
///
/// ## Examples
///
/// ```gleam
/// // jev_boot.resolve_key(settings, entries, seams) == #(Some("k"), None)
/// ```
pub fn resolve_key(
  settings: jev_settings.Settings,
  entries: List(secrets.Entry),
  seams: Seams,
) -> #(Option(String), Option(secrets.Failure)) {
  let named =
    list.filter(entries, fn(entry) { entry.name == settings.api_key_env })
  let #(resolved, failures) =
    secrets.resolve(
      named,
      running: seams.run,
      within: secrets.default_timeout_ms,
    )

  // A name the table resolved answers first, and the environment answers for
  // every other, which is the layering `secrets.store` gives a session.
  let lookup = fn(name) {
    case list.key_find(resolved, name) {
      Ok(value) -> Ok(value)
      Error(Nil) -> seams.getenv(name)
    }
  }
  #(
    transport.key_from(settings, lookup),
    list.first(failures) |> option.from_result,
  )
}

/// A key's presence as a report word.
fn key_state(demand: Demand, key: Option(String)) -> KeyState {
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

/// Reads the catalogue, when there is a key, and says what it makes of the
/// model.
fn survey(
  settings: jev_settings.Settings,
  demand: Demand,
  key: Option(String),
  naming: Naming,
  seams: Seams,
) -> Model {
  // With no feature, or no key, nothing is asked, so there is nothing to survey.
  case demand, key {
    Idle, _ -> NotWanted
    Wanted(_), None -> Unchecked
    Wanted(_), Some(_) -> {
      // The read is bounded by the secrets deadline so that a service that
      // accepts the connection and says nothing does not hold the start.
      let bound = int.min(settings.timeout_ms, secrets.default_timeout_ms)

      // A catalogue that cannot be read is reported, and one that is read is
      // judged for what it says of the model.
      case transport.call(seams.client(key, bound), jevelin.models()) {
        Error(failure) -> Unreadable(failure)
        Ok(catalogue) -> resolution(settings.model, naming, catalogue)
      }
    }
  }
}

/// What a catalogue says of a model name.
///
/// ## Examples
///
/// ```gleam
/// assert jev_boot.resolution("jev-1.14.0", jev_boot.Version, []) == jev_boot.Pinned("jev-1.14.0")
/// ```
pub fn resolution(
  model: String,
  naming: Naming,
  catalogue: List(jevelin.Model),
) -> Model {
  // A version id needs no catalogue, and an alias is found in it by name.
  case naming, list.find(catalogue, fn(entry) { entry.name == model }) {
    Version, _ -> Pinned(model)
    Alias, Error(Nil) -> Unresolved(model)
    Alias, Ok(listed) -> {
      let same_day =
        list.filter(catalogue, fn(entry) {
          naming_of(entry.name) == Version
          && entry.release_date == listed.release_date
        })

      // One version on the alias's date is what it points at; none or several
      // is a guess this module will not make.
      case same_day {
        [only] -> Resolved(model, only.name)
        _ -> Unresolved(model)
      }
    }
  }
}

/// Writes what startup found. A held key and a read catalogue are one `info`
/// line; every shortfall, and an alias that an `auto` rule rests on, is a
/// `warn`.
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
  log_model(logger, report)
  log_alias_with_auto(logger, report)
  log_no_key(logger, settings, report)
}

/// The model line, or the reason there is none.
fn log_model(logger: Logger, report: Report) -> Nil {
  case report.resolution {
    NotWanted ->
      log.info(logger, "jev.not_checked", [
        field.text(key: "reason", value: "no feature uses Jev"),
        field.text(key: "model", value: report.model),
      ])
    Unchecked -> Nil
    Unreadable(failure:) ->
      log.warn(logger, "jev.models_unavailable", [
        field.text(key: "model", value: report.model),
        field.text(key: "reason", value: failure_word(failure)),
      ])
    Pinned(name:) ->
      log.info(logger, "jev.model", [
        field.text(key: "model", value: name),
        field.text(key: "naming", value: "version"),
      ])
    Resolved(alias:, to:) ->
      log.info(logger, "jev.model", [
        field.text(key: "model", value: alias),
        field.text(key: "naming", value: "alias"),
        field.text(key: "resolves_to", value: to),
      ])
    Unresolved(alias:) ->
      log.info(logger, "jev.model", [
        field.text(key: "model", value: alias),
        field.text(key: "naming", value: "alias"),
        field.text(key: "resolves_to", value: "unknown"),
      ])
  }
}

/// The warning for an alias under an `auto` rule.
fn log_alias_with_auto(logger: Logger, report: Report) -> Nil {
  case report.routing, report.naming, report.auto_rules {
    project_settings.JevRouter, Alias, rules if rules > 0 ->
      log.warn(logger, "jev.alias_with_auto_rules", [
        field.text(key: "model", value: report.model),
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

/// A transport failure as a log word.
fn failure_word(failure: transport.Failure) -> String {
  case failure {
    transport.NoKey -> "no_key"
    transport.Unavailable -> "unavailable"
    transport.Invalid -> "invalid"
  }
}
