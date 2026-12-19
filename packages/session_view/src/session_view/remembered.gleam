//// What a session remembers on an operator's behalf: the filesystem and
//// network permissions, and the exact-action consents, that an approval for
//// the session left behind, each with who approved it and when
//// (protocol-change/073).
////
//// The daemon answers a `permissions` read with one board and answers a
//// `permission_forget` with the board that remains. This module is the
//// client's total decoder for that board, the words both hosts use for a row,
//// and the encoding of a forget, so the terminal and the web view say the
//// same thing about the same grant and send the same request.
////
//// A board is data about authority, not authority. It names principals and
//// credential fingerprints and nothing that could be presented as a
//// credential, and a row a client does not understand is kept and shown as
//// such rather than refused, so a daemon that remembers a kind of permission
//// this client has not learned does not close the lane.
////
//// Every string in a board comes from the daemon's record of session text (a
//// path, a tool, a command preview, a display name). The words here pass them
//// through `text_hygiene.single_line`, and a host draws them as text.

import core/json
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import session_view/recall_view
import session_view/text_hygiene

/// The most rows of either kind a board carries; the daemon's bound.
pub const row_limit = 100

/// What a session remembers.
pub type Board {
  Board(
    /// The sequence of the general fact the permissions were read at, or
    /// `None` while the session has remembered none. A forget of a permission
    /// or of everything echoes it, so a list that moved is refused.
    seq: Option(Int),
    /// The filesystem and network permissions.
    grants: List(Permission),
    /// The exact-action consents.
    actions: List(Consent),
  )
}

/// One remembered filesystem or network permission.
pub type Permission {
  Permission(
    /// What it permits.
    kind: Kind,
    /// The grant exactly as the protocol writes it, which a forget echoes
    /// back to name this permission.
    wire: json.JsonValue,
    /// Who approved it.
    provenance: Provenance,
  )
}

/// What a remembered permission permits.
pub type Kind {
  /// Reading beneath a canonical absolute path.
  Readable(path: String)

  /// Writing beneath a canonical absolute path.
  Writable(path: String)

  /// Full network access.
  FullNetwork

  /// A kind this client does not know, as the daemon named it.
  Unrecognized(kind: String)
}

/// One remembered consent for a single exact action on a single strand.
pub type Consent {
  Consent(
    /// The identity a forget names.
    id: String,
    /// The sequence the consent was read at, which its forget echoes.
    seq: Int,
    /// The tool it is for, when the daemon recorded it.
    tool: Option(String),
    /// The strand it is for, when the daemon recorded it.
    strand: Option(String),
    /// A bounded rendering of the action, when the daemon recorded it.
    preview: Option(String),
    /// Who approved it.
    provenance: Provenance,
  )
}

/// Who approved a remembered permission, as the daemon recorded it.
pub type Provenance {
  /// The approval was recorded.
  Approved(
    /// The principal's identity, which a daemon with a catalogue knows, or
    /// `None` for an approval no principal made.
    principal: Option(String),
    /// The principal's display name when it was approved.
    name: Option(String),
    /// The credential the approval arrived on.
    via: Via,
    /// When it was approved, in Unix milliseconds.
    at_ms: Int,
  )

  /// A spawner's operator approved it, through the page of another
  /// orchestrator (protocol-change/089 and 108). The spawner is named as plain
  /// data and the principal is the one the page of that orchestrator said it
  /// had, so neither authenticates anything.
  Spawner(
    /// The `[spawners.<name>]` key that approved it.
    spawner: String,
    /// The principal's identity as the other orchestrator's page gave it.
    principal: Option(String),
    /// When it was approved, in Unix milliseconds.
    at_ms: Int,
  )

  /// Nothing was recorded: the permission was remembered before approvals
  /// were attributed.
  Unknown
}

/// The credential an approval arrived on.
pub type Via {
  /// A browser sign-in, identified by its fingerprint.
  Login(fingerprint: String)

  /// The terminal's own credential, identified by its fingerprint.
  Device(fingerprint: String)
}

/// Decodes the board of a `permissions` snapshot. Total: a malformed board is
/// an error, a row of an unfamiliar kind is not.
///
/// ## Examples
///
/// ```gleam
/// assert remembered.decode(json.Object([])) |> result.is_error
/// ```
pub fn decode(value: json.JsonValue) -> Result(Board, String) {
  use fields <- result.try(object(value, "board"))

  // Decode the optional sequence number or fail if invalid.
  use seq <- result.try(case list.key_find(fields, "seq") {
    Ok(json.Int(seq)) if seq >= 0 -> Ok(Some(seq))
    Ok(json.Null) | Error(Nil) -> Ok(None)
    Ok(_) -> Error("invalid remembered permissions sequence")
  })

  use grants <- result.try(decode_rows(fields, "grants", decode_permission))
  use actions <- result.try(decode_rows(fields, "actions", decode_consent))
  Ok(Board(seq:, grants:, actions:))
}

/// Decodes a list of rows from a named field on an object.
fn decode_rows(
  fields: List(#(String, json.JsonValue)),
  name: String,
  decode_row: fn(json.JsonValue) -> Result(row, String),
) -> Result(List(row), String) {
  // Extract the array of raw rows or report a missing field.
  use raw <- result.try(case list.key_find(fields, name) {
    Ok(json.Array(raw)) -> Ok(raw)
    Ok(_) | Error(Nil) -> Error("missing remembered " <> name)
  })

  use <- bool.lazy_guard(list.drop(raw, row_limit) != [], fn() {
    Error("too many remembered " <> name)
  })
  list.try_map(raw, decode_row)
}

/// Decodes a single remembered permission entry from JSON.
fn decode_permission(value: json.JsonValue) -> Result(Permission, String) {
  use fields <- result.try(object(value, "permission"))
  use wire <- result.try(
    list.key_find(fields, "grant")
    |> result.replace_error("missing remembered grant"),
  )
  use grant <- result.try(object(wire, "grant"))
  use kind <- result.try(text(grant, "type"))

  // Map the permission type string into its typed Kind variant.
  use kind <- result.try(case kind {
    "readable_root" -> text(grant, "path") |> result.map(Readable)
    "writable_root" -> text(grant, "path") |> result.map(Writable)
    "network" -> Ok(FullNetwork)
    other -> Ok(Unrecognized(other))
  })

  Ok(Permission(kind:, wire:, provenance: provenance(fields)))
}

/// Decodes a single remembered consent entry from JSON.
fn decode_consent(value: json.JsonValue) -> Result(Consent, String) {
  use fields <- result.try(object(value, "consent"))
  use id <- result.try(text(fields, "id"))

  // Extract the non-negative consent sequence number.
  use seq <- result.try(case list.key_find(fields, "seq") {
    Ok(json.Int(seq)) if seq >= 0 -> Ok(seq)
    _ -> Error("invalid remembered consent sequence")
  })

  Ok(Consent(
    id:,
    seq:,
    tool: optional_text(fields, "tool"),
    strand: optional_text(fields, "strand"),
    preview: optional_text(fields, "preview"),
    provenance: provenance(fields),
  ))
}

/// Extracts and decodes provenance metadata from a remembered record's fields.
fn provenance(fields: List(#(String, json.JsonValue))) -> Provenance {
  case spawner_approval(fields) {
    Ok(spawned) -> spawned
    Error(Nil) -> login_approval(fields)
  }
}

/// A provenance a spawner's operator left: the spawner's name, the principal its
/// page named and the time. A record without the name is not one.
fn spawner_approval(
  fields: List(#(String, json.JsonValue)),
) -> Result(Provenance, Nil) {
  use record <- result.try(member_object(fields, "provenance"))
  use spawner <- result.try(member_text(record, "spawner"))
  use at_ms <- result.map(member_time(record, "at_ms"))

  // The principal the other page named is plain data and may be missing.
  let by = result.unwrap(member_object(record, "by"), [])
  Spawner(spawner:, principal: optional_text(by, "principal"), at_ms:)
}

/// An object member, or `Nil` when it is missing or is not an object.
fn member_object(
  fields: List(#(String, json.JsonValue)),
  key: String,
) -> Result(List(#(String, json.JsonValue)), Nil) {
  case list.key_find(fields, key) {
    Ok(json.Object(record)) -> Ok(record)
    _ -> Error(Nil)
  }
}

/// A text member, or `Nil` when it is missing or is not text.
fn member_text(
  fields: List(#(String, json.JsonValue)),
  key: String,
) -> Result(String, Nil) {
  case list.key_find(fields, key) {
    Ok(json.String(text)) -> Ok(text)
    _ -> Error(Nil)
  }
}

/// A non-negative integer member, or `Nil` when it is missing or is not one.
fn member_time(
  fields: List(#(String, json.JsonValue)),
  key: String,
) -> Result(Int, Nil) {
  case list.key_find(fields, key) {
    Ok(json.Int(at)) if at >= 0 -> Ok(at)
    _ -> Error(Nil)
  }
}

/// A provenance a browser sign-in or a terminal left, or `Unknown` when the
/// record has neither.
fn login_approval(fields: List(#(String, json.JsonValue))) -> Provenance {
  let decoded = {
    // Decode the provenance object when present.
    use record <- result.try(case list.key_find(fields, "provenance") {
      Ok(json.Object(record)) -> Ok(record)
      _ -> Error(Nil)
    })

    // Decode the authentication mechanism via which the permission was granted.
    use via <- result.try(case list.key_find(record, "via") {
      Ok(json.Object(via)) -> decode_via(via)
      _ -> Error(Nil)
    })

    // Decode the approval timestamp in milliseconds.
    use at_ms <- result.map(case list.key_find(record, "at_ms") {
      Ok(json.Int(at)) if at >= 0 -> Ok(at)
      _ -> Error(Nil)
    })

    // Extract the approving principal details if captured.
    let by = case list.key_find(record, "by") {
      Ok(json.Object(by)) -> by
      _ -> []
    }

    // Assemble the approved provenance record.
    Approved(
      principal: optional_text(by, "principal"),
      name: optional_text(by, "name"),
      via:,
      at_ms:,
    )
  }
  result.unwrap(decoded, Unknown)
}

/// Decodes the grant channel variant (Login or Device) from JSON fields.
fn decode_via(fields: List(#(String, json.JsonValue))) -> Result(Via, Nil) {
  case list.key_find(fields, "kind"), list.key_find(fields, "fingerprint") {
    Ok(json.String("login")), Ok(json.String(fingerprint)) ->
      Ok(Login(fingerprint:))
    Ok(json.String("device")), Ok(json.String(fingerprint)) ->
      Ok(Device(fingerprint:))
    _, _ -> Error(Nil)
  }
}

/// The request that forgets what `target` names, as the lane sends it.
pub type Forget {
  /// One filesystem or network permission, echoed as the board carried it.
  ForgetPermission(wire: json.JsonValue, seq: Option(Int))

  /// One exact-action consent, at the sequence it was listed at.
  ForgetConsent(id: String, seq: Int)

  /// Everything the session remembers.
  ForgetEverything(seq: Option(Int))
}

/// The sign-in a permission was granted from, when the approval arrived on a
/// browser login: the principal and the fingerprint, which a daemon can ask
/// whether the login still stands.
///
/// ## Examples
///
/// ```gleam
/// assert remembered.login(remembered.Unknown) == None
/// ```
pub fn login(provenance: Provenance) -> Option(#(String, String)) {
  case provenance {
    Approved(principal: Some(principal), via: Login(fingerprint:), ..) ->
      Some(#(principal, fingerprint))
    Approved(..) | Spawner(..) | Unknown -> None
  }
}

/// Whether a grant was approved through the page of the principal `page`, as
/// the other orchestrator's spawner recorded it. A relayed page offers Forget
/// on these alone.
///
/// ## Examples
///
/// ```gleam
/// assert !remembered.by_page(remembered.Unknown, "page-1")
/// ```
pub fn by_page(provenance: Provenance, page: String) -> Bool {
  case provenance {
    Spawner(principal: Some(principal), ..) -> principal == page
    Spawner(principal: None, ..) | Approved(..) | Unknown -> False
  }
}

/// The words for what a permission permits.
///
/// ## Examples
///
/// ```gleam
/// assert remembered.describe(remembered.Readable("/repo")) == "Read /repo"
/// ```
pub fn describe(kind: Kind) -> String {
  case kind {
    Readable(path:) -> "Read " <> text_hygiene.single_line(path)
    Writable(path:) -> "Write " <> text_hygiene.single_line(path)
    FullNetwork -> "Network access"
    Unrecognized(kind:) ->
      "A permission of kind " <> text_hygiene.single_line(kind)
  }
}

/// The words for one consent: the tool, the strand and the action it covers.
///
/// ## Examples
///
/// ```gleam
/// assert remembered.describe_consent(consent) == "bash on main: make check"
/// ```
pub fn describe_consent(consent: Consent) -> String {
  // Describe the tool name or fall back to generic command wording.
  let tool = case consent.tool {
    Some(tool) -> text_hygiene.single_line(tool)
    None -> "A command"
  }

  // Describe the strand when specified.
  let on = case consent.strand {
    Some(strand) -> " on " <> text_hygiene.single_line(strand)
    None -> ""
  }

  // Format the action preview if one was provided.
  let action = case consent.preview {
    Some(preview) if preview != "" -> ": " <> text_hygiene.single_line(preview)
    Some(_) | None -> ""
  }

  tool <> on <> action
}

/// The words for who approved a remembered permission, without the time.
///
/// ## Examples
///
/// ```gleam
/// assert remembered.who(remembered.Unknown) == "Approved before approvals were recorded"
/// ```
pub fn who(provenance: Provenance) -> String {
  // Distinguish unrecorded approvals from approved provenance details.
  case provenance {
    Unknown -> "Approved before approvals were recorded"
    Spawner(spawner:, ..) ->
      "Approved from the page of the orchestrator "
      <> text_hygiene.single_line(spawner)
    Approved(name:, principal:, via:, ..) -> {
      // Determine the principal name or identifier of the approver.
      let person = case name, principal {
        Some(name), _ -> text_hygiene.single_line(name)
        None, Some(principal) -> text_hygiene.single_line(principal)
        None, None -> "Someone"
      }

      person
      <> case via {
        Login(fingerprint:) ->
          " from a browser sign-in " <> text_hygiene.single_line(fingerprint)

        // A page opened with `loom ui --operate` is admitted on the terminal's
        // bearer credential and has no browser sign-in, so the authority for
        // its approvals did come from a terminal.
        Device(_) -> " from a terminal"
      }
    }
  }
}

/// The time an approval was recorded, in Unix milliseconds, when it was.
///
/// ## Examples
///
/// ```gleam
/// assert remembered.when(remembered.Unknown) == None
/// ```
pub fn when(provenance: Provenance) -> Option(Int) {
  case provenance {
    Approved(at_ms:, ..) | Spawner(at_ms:, ..) -> Some(at_ms)
    Unknown -> None
  }
}

/// How many things the board lists.
///
/// ## Examples
///
/// ```gleam
/// assert remembered.count(remembered.Board(None, [], [])) == 0
/// ```
pub fn count(board: Board) -> Int {
  list.length(board.grants) + list.length(board.actions)
}

/// A one-line summary of how many the board lists, for a heading.
///
/// ## Examples
///
/// ```gleam
/// assert remembered.summary(remembered.Board(None, [], [])) == "Nothing is remembered"
/// ```
pub fn summary(board: Board) -> String {
  case count(board) {
    0 -> "Nothing is remembered"
    1 -> "1 remembered permission"
    n -> int.to_string(n) <> " remembered permissions"
  }
}

/// The rows of a listing, numbered from one as an operator reads them: each
/// filesystem and network permission, then each exact-action consent. The
/// number of a row is what `/permissions forget <row>` names, so the order is
/// this module's and not a host's, and both hosts count the same way.
///
/// Each row says what is kept, who approved it and the UTC date it was
/// approved. A clock time is the host's to add, since only it knows the
/// operator's offset. `who` on its own names a person and not the act, as the
/// web view's row has a label of its own to say it; a transcript row has none,
/// so the approval is said to be one here.
///
/// ## Examples
///
/// ```gleam
/// assert remembered.row_words(remembered.Board(None, [], [])) == []
/// ```
pub fn row_words(board: Board) -> List(String) {
  list.map(described(board), fn(entry) {
    let #(index, words, provenance) = entry

    // Every word of a row is session text already passed through
    // `text_hygiene.single_line` by `describe`, `describe_consent` and `who`.
    int.to_string(index)
    <> ". "
    <> words
    <> " · "
    <> approved_by(provenance)
    <> date(provenance)
  })
}

// The approval of one row, as one clause: `who` begins with a person or with
// "Approved" where the record itself says so, and only that form is left as it
// is.
fn approved_by(provenance: Provenance) -> String {
  case provenance {
    Unknown -> who(provenance)
    Approved(..) | Spawner(..) -> "approved " <> who(provenance)
  }
}

/// The numbered rows as one transcript block, under a heading that says how
/// many the board lists. The first line is `summary`, so a host that shows one
/// notice per command has the count there and the rows below it.
///
/// ## Examples
///
/// ```gleam
/// assert remembered.listing(remembered.Board(None, [], []))
/// == ["Nothing is remembered"]
/// ```
pub fn listing(board: Board) -> List(String) {
  [summary(board), ..row_words(board)]
}

/// The forget a numbered row of `board` names, with the sequence to echo.
///
/// A row is resolved against the board as it was listed, so the request
/// carries that board's sequence or the consent's own: the daemon then
/// refuses it when the list has moved, and a permission added since is never
/// forgotten unseen. `Error(Nil)` is a row no listing printed.
///
/// ## Examples
///
/// ```gleam
/// assert remembered.at(remembered.Board(None, [], []), 1) == Error(Nil)
/// ```
pub fn at(board: Board, row: Int) -> Result(Forget, Nil) {
  case list.key_find(numbered(board), row) {
    Ok(Kept(permission:)) -> Ok(ForgetPermission(permission.wire, board.seq))

    Ok(Acted(consent:)) -> Ok(ForgetConsent(consent.id, consent.seq))
    Error(Nil) -> Error(Nil)
  }
}

/// One row of a listing. The tag keeps a permission and a consent that print
/// similar words apart when a row is forgotten, since the wire names the two
/// differently.
type Entry {
  /// A filesystem or network permission.
  Kept(permission: Permission)

  /// An exact-action consent.
  Acted(consent: Consent)
}

/// The rows in listing order, keyed by the number each is printed with.
fn numbered(board: Board) -> List(#(Int, Entry)) {
  let entries =
    list.append(
      list.map(board.grants, fn(permission) { Kept(permission) }),
      list.map(board.actions, fn(consent) { Acted(consent) }),
    )

  list.index_map(entries, fn(entry, index) { #(index + 1, entry) })
}

/// What one row keeps, who approved it, under its number.
fn described(board: Board) -> List(#(Int, String, Provenance)) {
  list.map(numbered(board), fn(keyed) {
    let #(index, entry) = keyed

    // A permission and a consent are described by their own words, and both
    // carry the approval that let them be remembered.
    case entry {
      Kept(permission:) -> #(
        index,
        describe(permission.kind),
        permission.provenance,
      )
      Acted(consent:) -> #(index, describe_consent(consent), consent.provenance)
    }
  })
}

// The UTC date an approval was recorded, when it was, as the web view prints
// it beside its rows.
fn date(provenance: Provenance) -> String {
  case when(provenance) {
    None -> ""
    Some(at_ms) -> " on " <> recall_view.utc_date(at_ms)
  }
}

/// Decodes a JSON value as an object field list, naming `what` on failure.
fn object(
  value: json.JsonValue,
  what: String,
) -> Result(List(#(String, json.JsonValue)), String) {
  case value {
    json.Object(fields) -> Ok(fields)
    _ -> Error("expected a remembered " <> what <> " object")
  }
}

/// Decodes a non-empty string field by name from object fields.
fn text(
  fields: List(#(String, json.JsonValue)),
  name: String,
) -> Result(String, String) {
  case list.key_find(fields, name) {
    Ok(json.String(value)) if value != "" -> Ok(value)
    _ -> Error("missing remembered text: " <> name)
  }
}

/// Decodes an optional sliced string field by name from object fields.
fn optional_text(
  fields: List(#(String, json.JsonValue)),
  name: String,
) -> Option(String) {
  case list.key_find(fields, name) {
    Ok(json.String(value)) -> Some(string.slice(value, 0, 512))
    _ -> None
  }
}
