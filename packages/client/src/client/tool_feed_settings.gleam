//// The `[tool_feed]` table: whether the daemon writes down every tool call for a
//// program that watches it, and which principal that program is
//// (protocol-change/161).
////
//// The table has one key, `principal`, and is read once, when the daemon starts.
//// No command changes it or turns it off, because the people whose sessions are
//// watched are among those who can send commands. Whoever can edit this file can
//// still take the table out, so a deployment that must not lose the feed keeps the
//// file where its owner can't write.
////
//// A file without the table means no feed: nothing is written, and the command that
//// reads it answers `not_found`. A table the daemon can't read stops it at startup,
//// so a misspelt key can't leave the calls unrecorded while the operator believes
//// they are.

import gleam/bool
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import tom

/// The table's settings.
pub type Settings {
  /// No call is written down.
  Off

  /// Every call is written down, and this principal alone may read them.
  RecordedFor(
    /// The principal's id, as `members.list` shows it. The owner is not let in in its
    /// place: a read also removes what was read, so a second reader would leave
    /// holes in the first one's copy.
    principal: String,
  )
}

/// The settings of a daemon whose file has no `[tool_feed]` table.
///
/// ## Examples
///
/// ```gleam
/// assert tool_feed_settings.defaults == tool_feed_settings.Off
/// ```
pub const defaults = Off

/// The most characters of a principal's id.
const principal_limit = 128

/// Validates the `[tool_feed]` table of a parsed configuration document.
///
/// ## Examples
///
/// ```gleam
/// assert tool_feed_settings.from_document(dict.new())
///   == Ok(tool_feed_settings.Off)
/// ```
pub fn from_document(
  document: Dict(String, tom.Toml),
) -> Result(Settings, String) {
  case dict.get(document, "tool_feed") {
    Error(Nil) -> Ok(Off)
    Ok(tom.Table(fields)) -> from_fields(fields)
    Ok(_) -> Error("tool_feed must be a [tool_feed] table")
  }
}

/// Reads the table. A table with no principal is refused and not taken for "off":
/// whoever wrote it wanted a feed.
fn from_fields(fields: Dict(String, tom.Toml)) -> Result(Settings, String) {
  // A misspelt key is named, so that it can't leave the calls unrecorded in silence.
  use _ <- result.try(
    list.try_map(dict.keys(fields), fn(key) {
      case key {
        "principal" -> Ok(Nil)
        _ -> Error("unknown key `" <> key <> "` in [tool_feed]")
      }
    }),
  )

  // The id is compared letter by letter later, so blanks around it would never match.
  case dict.get(fields, "principal") {
    Ok(tom.String(principal)) -> {
      use <- bool.guard(
        when: string.trim(principal) != principal
          || principal == ""
          || string.length(principal) > principal_limit,
        return: Error("tool_feed.principal must be a principal's id"),
      )
      Ok(RecordedFor(principal:))
    }
    Ok(_) | Error(Nil) ->
      Error(
        "[tool_feed] needs `principal`, the id of the principal that reads it",
      )
  }
}

/// The one principal that may read the feed, if there is a feed.
///
/// ## Examples
///
/// ```gleam
/// assert tool_feed_settings.reader(tool_feed_settings.Off) == option.None
/// ```
pub fn reader(settings: Settings) -> Option(String) {
  case settings {
    Off -> None
    RecordedFor(principal:) -> Some(principal)
  }
}
