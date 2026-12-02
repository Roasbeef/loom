//// The `[insights]` table: whether the daemon is in development mode for the
//// Insights feed (protocol-change/135).
////
//// The table has one key, `development`. With `"on"` the daemon serves the
//// Insights feed's replies and the clients show the sample inside the real
//// app, so the feed can be tried before it ships. With `"off"`, which is the
//// default and also what a file without the table means, none of that is
//// reachable and a release build behaves as it did before the feed existed.
////
//// This module only decodes the value and carries it. Nothing here opens a
//// route or a socket arm: the code that serves the feed reads
//// `Settings.development` from the daemon's `Config` and decides for itself.
////
//// The daemon reads the table once, when it starts. A value other than the two
//// spellings, and an unknown key, are refused by name and so stop the daemon
//// at startup. A mistyped `"On"` therefore cannot leave the feature quietly
//// off while the operator believes it is on.

import gleam/dict.{type Dict}
import gleam/list
import gleam/result
import tom

/// Whether the daemon is in development mode.
pub type Development {
  /// The feed is not reachable. This is the default.
  DevelopmentOff

  /// The daemon serves the feed's replies and shows the sample for trial.
  DevelopmentOn
}

/// The table's settings.
pub type Settings {
  Settings(
    /// Whether development mode is on, read once when the daemon starts.
    development: Development,
  )
}

/// The settings of a daemon whose file has no `[insights]` table.
///
/// ## Examples
///
/// ```gleam
/// assert insights_settings.defaults.development
///   == insights_settings.DevelopmentOff
/// ```
pub const defaults = Settings(development: DevelopmentOff)

/// Validates the `[insights]` table of a parsed configuration document.
///
/// ## Examples
///
/// ```gleam
/// assert insights_settings.from_document(dict.new())
///   == Ok(insights_settings.defaults)
/// ```
pub fn from_document(
  document: Dict(String, tom.Toml),
) -> Result(Settings, String) {
  case dict.get(document, "insights") {
    Error(Nil) -> Ok(defaults)
    Ok(tom.Table(fields)) -> from_fields(fields)
    Ok(_) -> Error("insights must be an [insights] table")
  }
}

/// Reads the table. An unknown key is refused by name, so a misspelt
/// `development` does not leave the default in force without a word.
fn from_fields(fields: Dict(String, tom.Toml)) -> Result(Settings, String) {
  use _ <- result.try(
    list.try_map(dict.keys(fields), fn(key) {
      case key {
        "development" -> Ok(Nil)
        _ -> Error("unknown key `" <> key <> "` in [insights]")
      }
    }),
  )
  use development <- result.map(development(fields))
  Settings(development:)
}

/// The mode, or off when the key is absent. Only the two lower-case strings
/// are values; every other string, and every other type, is refused.
fn development(fields: Dict(String, tom.Toml)) -> Result(Development, String) {
  case dict.get(fields, "development") {
    Error(Nil) -> Ok(defaults.development)
    Ok(tom.String("off")) -> Ok(DevelopmentOff)
    Ok(tom.String("on")) -> Ok(DevelopmentOn)
    Ok(_) -> Error("insights.development must be \"off\" or \"on\"")
  }
}
