//// The `[jev]` table: how the daemon reaches the Jev service
//// (docs/design-notes/project-jev-routing.md, section 10).
////
//// The keys sit in their own table, and not in `[project]`, because they
//// describe the service and a second caller of it would share them.
////
//// ## Where a request may go
////
//// There are two services and neither has an address in the file. The hosted one
//// is at the origin fixed in `jevelin`, so a mistaken or hostile file cannot
//// point the bearer key at another host. The local one is at `127.0.0.1`, fixed
//// in `client/jev`, and only its port is a setting (protocol-change/139), so a
//// file cannot send messages that were meant to stay to another machine.
////
//// The daemon reads the table once, when it starts. An unknown key is refused
//// by name, as `[project]` refuses one, so a misspelt `timeout_ms` does not
//// leave the default in force without a word.

import gleam/dict.{type Dict}
import gleam/list
import gleam/result
import gleam/string
import jevelin
import project/jev
import tom

/// Which service answers.
pub type Service {
  /// Jev's own.
  Hosted

  /// A service on this machine, at this port.
  Local(port: Int)
}

/// The settings of the service in force.
pub type Settings {
  Settings(
    /// Which service answers.
    service: Service,
    /// The environment variable that holds the hosted service's key. The key
    /// itself is never a file value, and it is read only when the hosted service
    /// is the one in force. The name is kept for either, because the variable is
    /// a secret whether or not it is used.
    api_key_env: String,
    /// The model or alias sent with each request. A version id keeps a
    /// verdict stable across a service's releases.
    model: String,
    /// The bound on one request, in milliseconds.
    timeout_ms: Int,
  )
}

/// Both services as a file sets them, whichever is in force.
pub type Services {
  Services(hosted: Settings, local: Settings)
}

/// The least a request may be bounded to, in milliseconds.
pub const min_timeout_ms = 500

/// The most a request may be bounded to, in milliseconds.
pub const max_timeout_ms = 30_000

/// The settings of a daemon whose file has no `[jev]` table.
///
/// ## Examples
///
/// ```gleam
/// assert jev_settings.defaults.timeout_ms == 3000
/// ```
pub const defaults =
  Settings(
    service: Hosted,
    api_key_env: "JEV_API_KEY",
    model: jevelin.latest,
    timeout_ms: 3000,
  )

/// The port a local service is expected at when `[jev.local]` names none.
pub const default_port = 8009

/// The model asked of a local service when `[jev.local]` names none.
pub const default_local_model = "kev-latest"

/// The settings in force: those of the service that `[jev] service` names. The
/// tables of both are checked, so a mistake in one shows before it is used.
///
/// ## Examples
///
/// ```gleam
/// assert jev_settings.from_document(dict.new()) == Ok(jev_settings.defaults)
/// ```
pub fn from_document(
  document: Dict(String, tom.Toml),
) -> Result(Settings, String) {
  use fields <- result.try(table(document))
  use found <- result.try(services(document))

  // The word names a service, and nothing else does.
  case dict.get(fields, "service") {
    Error(Nil) | Ok(tom.String("hosted")) -> Ok(found.hosted)
    Ok(tom.String("local")) -> Ok(found.local)
    Ok(_) -> Error("jev.service must be \"hosted\" or \"local\"")
  }
}

/// Both services as the file sets them, for a comparison that asks each.
///
/// ## Examples
///
/// ```gleam
/// // jev_settings.services(dict.new()) -> Ok(Services(hosted, local))
/// ```
pub fn services(document: Dict(String, tom.Toml)) -> Result(Services, String) {
  use fields <- result.try(table(document))
  use _ <- result.try(known_keys(
    dict.keys(fields),
    ["service", "api_key_env", "model", "timeout_ms", "local"],
    "[jev]",
  ))
  use api_key_env <- result.try(text(
    fields,
    "jev.",
    "api_key_env",
    defaults.api_key_env,
    variable_name,
  ))
  use model <- result.try(text(
    fields,
    "jev.",
    "model",
    defaults.model,
    jev.valid_model,
  ))
  use timeout_ms <- result.try(timeout(fields, "jev."))
  use local <- result.map(local_from(fields, api_key_env))
  Services(
    hosted: Settings(service: Hosted, api_key_env:, model:, timeout_ms:),
    local:,
  )
}

/// The `[jev]` table, or an empty one when the file has none.
fn table(
  document: Dict(String, tom.Toml),
) -> Result(Dict(String, tom.Toml), String) {
  case dict.get(document, "jev") {
    Error(Nil) -> Ok(dict.new())
    Ok(tom.Table(fields)) -> Ok(fields)
    Ok(_) -> Error("jev must be a [jev] table")
  }
}

/// The local service's settings, from `[jev.local]` or its defaults.
fn local_from(
  jev_fields: Dict(String, tom.Toml),
  api_key_env: String,
) -> Result(Settings, String) {
  // A file with no table of its own leaves every default.
  let table = case dict.get(jev_fields, "local") {
    Error(Nil) -> Ok(dict.new())
    Ok(tom.Table(fields)) -> Ok(fields)
    Ok(_) -> Error("jev.local must be a [jev.local] table")
  }

  use fields <- result.try(table)
  use _ <- result.try(known_keys(
    dict.keys(fields),
    ["port", "model", "timeout_ms"],
    "[jev.local]",
  ))

  // The port is the only part of the address a file can say.
  let port = case dict.get(fields, "port") {
    Error(Nil) -> Ok(default_port)
    Ok(tom.Int(value)) if value >= 1 && value <= 65_535 -> Ok(value)
    Ok(_) -> Error("jev.local.port must be an integer from 1 to 65535")
  }

  use port <- result.try(port)
  use model <- result.try(text(
    fields,
    "jev.local.",
    "model",
    default_local_model,
    jev.valid_model,
  ))
  use timeout_ms <- result.map(timeout(fields, "jev.local."))
  Settings(service: Local(port:), api_key_env:, model:, timeout_ms:)
}

/// Refuses a key that is not one of `allowed`, by name. An address or a key
/// for the local service is refused here, since there is no such setting.
fn known_keys(
  keys: List(String),
  allowed: List(String),
  place: String,
) -> Result(Nil, String) {
  list.try_each(keys, fn(key) {
    case list.contains(allowed, key) {
      True -> Ok(Nil)
      False -> Error("unknown key `" <> key <> "` in " <> place)
    }
  })
}

/// The bound on one request, or the default when absent. `prefix` names the
/// table in a refusal, as it does for `text`.
fn timeout(
  fields: Dict(String, tom.Toml),
  prefix: String,
) -> Result(Int, String) {
  // Only an integer in range is a bound; a string or a number outside it is not.
  case dict.get(fields, "timeout_ms") {
    Error(Nil) -> Ok(defaults.timeout_ms)
    Ok(tom.Int(value)) if value >= min_timeout_ms && value <= max_timeout_ms ->
      Ok(value)
    Ok(_) -> Error(prefix <> "timeout_ms must be an integer from 500 to 30000")
  }
}

/// A string key that must satisfy `valid`, or the default when absent.
fn text(
  fields: Dict(String, tom.Toml),
  prefix: String,
  key: String,
  default: String,
  valid: fn(String) -> Bool,
) -> Result(String, String) {
  case dict.get(fields, key) {
    Error(Nil) -> Ok(default)
    Ok(tom.String(value)) ->
      case valid(value) {
        True -> Ok(value)
        False -> Error(prefix <> key <> " is not a valid value")
      }
    Ok(_) -> Error(prefix <> key <> " must be a string")
  }
}

/// Whether a name can be an environment variable: letters, digits and
/// underscores, not starting with a digit, at most 64 characters.
///
/// ## Examples
///
/// ```gleam
/// assert jev_settings.variable_name("JEV_API_KEY")
/// assert !jev_settings.variable_name("1KEY")
/// ```
pub fn variable_name(name: String) -> Bool {
  let characters = string.to_graphemes(name)

  // An empty name is no name, and the first character may not be a digit.
  case characters {
    [] -> False
    [first, ..] ->
      list.length(characters) <= 64
      && !string.contains("0123456789", first)
      && list.all(characters, fn(each) {
        string.contains(
          "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_",
          each,
        )
      })
  }
}
