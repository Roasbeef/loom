//// The owner's way to a project's shared files, over the control socket and over
//// HTTP (protocol-change/151).
////
//// A list, a pin or a removal is a control command, because its request and its
//// answer are small. The contents are not. A control frame holds 65,536 bytes, so
//// a file of 200 MB sent through frames would be thousands of them on the socket
//// that everything else a client does shares. So contents travel as the body of an
//// HTTP request on the same listener, under the same bearer credential, streamed
//// to and from the disk in pieces and never held in memory whole.
////
//// Nothing here decides anything about files. `client/project_store` holds the
//// rules, and this module checks what is the daemon's to check: that the project
//// exists, and that an archived one is only read. Whoever calls has already found
//// that the caller is the owner.
////
//// ## Flow
////
//// `listed` / `versions` / `pinned` / `removed` / `restored` / `cleared` for the
//// commands, `receive` and `send` for the contents.
////
//// 1. Each command answers its reply body, or a refusal with a code of the control
////    protocol and words.
//// 2. `receive` reads a request's body into an upload and names it, and answers
////    with the version it made.
//// 3. `send` answers a version's contents from the disk.

import client/project_store.{type Store}
import core/json.{type JsonValue}
import gleam/bit_array
import gleam/bool
import gleam/bytes_tree
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import mist
import session_view/pasted_image
import simplifile
import storage/catalogue
import storage/project_files

/// The files on one page of `projects.files`. A reply frame holds 65,536 bytes,
/// and a page of the longest names fits it.
pub const page_files = 50

/// How many bytes of an upload are gathered before they are written. A packet is
/// far smaller, and a write for each would open the file for each.
const piece_bytes = 1_048_576

/// The longest refused body that is read and dropped so that the refusal can be
/// heard. A longer one costs more to read than its sender learns from the words.
const discarded_bytes = 67_108_864

/// The owner's view of every project's files.
pub type Shelf {
  Shelf(
    /// The files.
    store: Store,
    /// Whether a project exists, and whether it is active or archived. The error
    /// is a code of the control protocol.
    project: fn(String) -> Result(catalogue.ProjectState, String),
  )
}

/// Why a request did nothing.
pub type Refusal {
  Refusal(
    /// The control protocol's code.
    code: String,
    /// The reason in words, for the person who asked.
    words: String,
  )
}

/// A shelf that knows no project, for a control that serves only a board.
///
/// ## Examples
///
/// ```gleam
/// // project_shelf.listed(project_shelf.none(), "p-1", "") is `not_found`
/// ```
pub fn none() -> Shelf {
  Shelf(
    store: project_store.Store(
      state_root: "/nonexistent",
      limits: project_store.default_limits,
      now_ms: fn() { 0 },
    ),
    project: fn(_) { Error("not_found") },
  )
}

// --- commands ----------------------------------------------------------------

/// `projects.files`: a page of the files after a name, and what they all take up.
///
/// ## Examples
///
/// ```gleam
/// // project_shelf.listed(shelf, "p-1", "")
/// ```
pub fn listed(
  shelf: Shelf,
  project: String,
  after: String,
) -> Result(JsonValue, Refusal) {
  use _state <- result.try(known(shelf, project))
  use page <- result.map(
    project_store.listing(shelf.store, project, after, page_files)
    |> refused,
  )
  let entries = page.listing.entries

  // A full page may be the last one, which costs a client one empty read.
  let next = case list.drop(entries, page_files - 1), list.last(entries) {
    [_, ..], Ok(entry) -> json.String(entry.version.name)
    _, _ -> json.Null
  }

  json.Object([
    #("project", json.String(project)),
    #("revision", json.Int(page.listing.revision)),
    #("files", json.Array(list.map(entries, entry_json))),
    #("next", next),
    #("usage", usage_json(shelf.store, page.usage)),
  ])
}

/// `projects.file_versions`: what a name stands for and stood for, newest first.
///
/// ## Examples
///
/// ```gleam
/// // project_shelf.versions(shelf, "p-1", "plan.md")
/// ```
pub fn versions(
  shelf: Shelf,
  project: String,
  name: String,
) -> Result(JsonValue, Refusal) {
  use _state <- result.try(known(shelf, project))
  use found <- result.try(
    project_store.history(shelf.store, project, name) |> refused,
  )

  // A name that never stood for anything has no history to show.
  case found {
    [] -> Error(Refusal("not_found", "no such file"))
    [_, ..] ->
      Ok(
        json.Object([
          #("project", json.String(project)),
          #("name", json.String(name)),
          #("versions", json.Array(list.map(found, version_json))),
        ]),
      )
  }
}

/// `projects.pin_file`: pins a file or takes its pin away.
///
/// ## Examples
///
/// ```gleam
/// // project_shelf.pinned(shelf, "p-1", "plan.md", project_files.Pinned)
/// ```
pub fn pinned(
  shelf: Shelf,
  project: String,
  name: String,
  pin: project_files.Pin,
) -> Result(JsonValue, Refusal) {
  use Nil <- result.try(writable(shelf, project))
  use Nil <- result.map(
    project_store.set_pin(shelf.store, project, name, pin) |> refused,
  )
  named(project, name)
}

/// `projects.remove_file`: takes a file off the list and keeps its contents as an
/// old version.
///
/// ## Examples
///
/// ```gleam
/// // project_shelf.removed(shelf, "p-1", "plan.md")
/// ```
pub fn removed(
  shelf: Shelf,
  project: String,
  name: String,
) -> Result(JsonValue, Refusal) {
  use Nil <- result.try(writable(shelf, project))
  use Nil <- result.map(
    project_store.remove(shelf.store, project, name) |> refused,
  )
  named(project, name)
}

/// `projects.restore_file`: makes a name stand for an old version's contents
/// again, by whoever wrote them.
///
/// ## Examples
///
/// ```gleam
/// // project_shelf.restored(shelf, "p-1", 12)
/// ```
pub fn restored(
  shelf: Shelf,
  project: String,
  version: Int,
) -> Result(JsonValue, Refusal) {
  use Nil <- result.try(writable(shelf, project))
  use saved <- result.map(
    project_store.restore(shelf.store, project, version)
    |> refused,
  )
  json.Object([#("project", json.String(project)), ..saved_fields(saved)])
}

/// `projects.clear_file_history`: forgets every old version now, and answers what
/// the files take up after.
///
/// ## Examples
///
/// ```gleam
/// // project_shelf.cleared(shelf, "p-1")
/// ```
pub fn cleared(shelf: Shelf, project: String) -> Result(JsonValue, Refusal) {
  use Nil <- result.try(writable(shelf, project))
  use usage <- result.map(
    project_store.clear_history(shelf.store, project) |> refused,
  )
  json.Object([
    #("project", json.String(project)),
    #("usage", usage_json(shelf.store, usage)),
  ])
}

// --- contents ----------------------------------------------------------------

/// `PUT /v2/projects/<id>/files?name=<name>`: saves the request's body under the
/// name, as the owner's.
///
/// The body must declare its length, so a file that can't fit is refused before
/// any of it is stored, and a connection that ends early never leaves a file that
/// is short.
///
/// ## Examples
///
/// ```gleam
/// // project_shelf.receive(shelf, request, "p-1")
/// ```
pub fn receive(
  shelf: Shelf,
  request: Request(mist.Connection),
  project: String,
) -> Response(mist.ResponseData) {
  // Whatever can be refused is refused before a byte is stored.
  let outcome = case welcomed(shelf, request, project) {
    // Closing on a body that is still arriving resets the connection, and the
    // sender would then read a lost connection where the refusal was.
    Error(refusal) -> {
      discard(request)
      Error(refusal)
    }

    Ok(#(name, declared, upload)) -> {
      use upload <- result.try(gathered(request, upload, declared))
      use saved <- result.map(
        project_store.finish(
          shelf.store,
          project,
          upload,
          name,
          project_files.Owner,
        )
        |> refused,
      )
      json.Object([
        #("project", json.String(project)),
        #("name", json.String(name)),
        ..saved_fields(saved)
      ])
    }
  }

  // A refusal may leave part of the body unread, so the connection can't carry
  // another request.
  answered(outcome) |> response.set_header("connection", "close")
}

/// Everything that can refuse an upload before its body is read: the name, the
/// declared length, and a place to put it.
fn welcomed(
  shelf: Shelf,
  request: Request(mist.Connection),
  project: String,
) -> Result(#(String, Int, project_store.Upload), Refusal) {
  use Nil <- result.try(writable(shelf, project))
  use name <- result.try(query(request, "name"))
  use Nil <- result.try(
    project_files.valid_name(name)
    |> result.map_error(fn(_) {
      Refusal("bad_request", "a file's name is a relative path")
    }),
  )
  use declared <- result.try(declared_length(request))
  use upload <- result.map(
    project_store.begin(shelf.store, project, declared) |> refused,
  )
  #(name, declared, upload)
}

/// Reads and drops the body of a refused upload, when it is short enough to be
/// worth it. A sender that waits to be told to go on has sent none.
fn discard(request: Request(mist.Connection)) -> Nil {
  // Only a body of a known length is certain to end.
  case declared_length(request), request.get_header(request, "expect") {
    Ok(length), Error(Nil) if length > 0 && length <= discarded_bytes ->
      case mist.stream(request) {
        Ok(pull) -> dropped(pull(piece_bytes))
        Error(_) -> Nil
      }
    _, _ -> Nil
  }
}

/// Reads on to the end of the body and keeps none of it.
fn dropped(read: Result(mist.Chunk, mist.ReadError)) -> Nil {
  // A sender that went away has nobody left to answer, so it ends the read too.
  case read {
    Ok(mist.Chunk(consume:, ..)) -> dropped(consume(piece_bytes))
    Ok(mist.Done) | Error(_) -> Nil
  }
}

/// `GET /v2/projects/<id>/files/<version>`: a version's contents.
///
/// They are answered as bytes to be saved and never as a type a browser would
/// draw, because a worker may have written them after reading what strangers
/// wrote. The digest is a header, so that a client can check what it received.
///
/// ## Examples
///
/// ```gleam
/// // project_shelf.send(shelf, "p-1", "12")
/// ```
pub fn send(
  shelf: Shelf,
  project: String,
  version: String,
) -> Response(mist.ResponseData) {
  let outcome = {
    use _state <- result.try(known(shelf, project))
    use number <- result.try(
      int.parse(version)
      |> result.replace_error(Refusal("not_found", "no such version")),
    )
    use #(found, path) <- result.try(
      project_store.path(shelf.store, project, number) |> refused,
    )
    use body <- result.map(
      mist.send_file(path, offset: 0, limit: None)
      |> result.replace_error(Refusal(
        "unavailable",
        "the contents can't be read",
      )),
    )
    #(found, body)
  }

  // Contents are the file itself, and a refusal is a JSON object as for a save.
  case outcome {
    Error(refusal) -> answered(Error(refusal))
    Ok(#(found, body)) ->
      response.new(200)
      |> response.set_body(body)
      |> response.set_header("content-type", "application/octet-stream")
      |> response.set_header("content-disposition", "attachment")
      |> response.set_header("x-content-type-options", "nosniff")
      |> response.set_header("cache-control", "private, no-store")
      |> response.set_header("x-loom-digest", found.digest)
  }
}

/// One version as the web page's viewer is given it. A picture of one of the
/// four raster types the page draws is answered as that type, judged by its own
/// first bytes and never by its name; everything else is an attachment of
/// unnamed bytes. The store's name for the file is offered as the download's
/// name, cut to characters a header can hold.
///
/// ## Examples
///
/// ```gleam
/// // project_shelf.shown(shelf, "p-1", 3)
/// ```
pub fn shown(
  shelf: Shelf,
  project: String,
  version: Int,
) -> Response(mist.ResponseData) {
  let outcome = {
    use _state <- result.try(known(shelf, project))
    use #(found, path) <- result.try(
      project_store.path(shelf.store, project, version) |> refused,
    )
    use body <- result.map(
      mist.send_file(path, offset: 0, limit: None)
      |> result.replace_error(Refusal(
        "unavailable",
        "the contents can't be read",
      )),
    )
    #(found, picture_type(found, path), body)
  }

  // A refusal is a JSON object, as for the bearer route.
  case outcome {
    Error(refusal) -> answered(Error(refusal))
    Ok(#(found, kind, body)) -> {
      // A refusal is a JSON object, as for the bearer route.
      let #(content_type, disposition) = case kind {
        Some(mime_type) -> #(mime_type, "inline")
        None -> #("application/octet-stream", "attachment")
      }

      response.new(200)
      |> response.set_body(body)
      |> response.set_header("content-type", content_type)
      |> response.set_header(
        "content-disposition",
        disposition <> "; filename=\"" <> header_name(found.name) <> "\"",
      )
      |> response.set_header("x-content-type-options", "nosniff")
      |> response.set_header("cache-control", "private, no-store")
    }
  }
}

/// The raster type a version's bytes are, when they are one and small enough
/// for the page to draw.
fn picture_type(found: project_files.Version, path: String) -> Option(String) {
  // A file past the page's limit is downloaded and never drawn.
  case found.size <= pasted_image.max_image_bytes {
    True ->
      simplifile.read_bits(path)
      |> option.from_result
      |> option.then(pasted_image.media_type)
    False -> None
  }
}

/// The last part of a file's name with everything but letters, digits, dots,
/// dashes and underscores replaced, so it can sit in a header.
///
/// ## Examples
///
/// ```gleam
/// assert project_shelf.header_name("notes/a \"b\".md") == "a__b_.md"
/// ```
pub fn header_name(name: String) -> String {
  let last =
    string.split(name, "/")
    |> list.last
    |> result.unwrap("file")

  string.to_graphemes(last)
  |> list.map(fn(mark) {
    case string.contains(header_marks, mark) {
      True -> mark
      False -> "_"
    }
  })
  |> string.concat
}

/// The characters a download's name keeps.
const header_marks =
  "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_"

/// Reads the whole of a body into an upload, a piece at a time. A body that ends
/// before the length it declared clears the upload away.
fn gathered(
  request: Request(mist.Connection),
  upload: project_store.Upload,
  declared: Int,
) -> Result(project_store.Upload, Refusal) {
  case mist.stream(request) {
    Error(_) -> cut_short(upload)
    Ok(pull) -> pulled(pull(piece_bytes), upload, [], 0, declared)
  }
}

/// Takes what one read gave, writes a piece once enough has gathered, and reads
/// on. `left` is what the sender still owes.
fn pulled(
  read: Result(mist.Chunk, mist.ReadError),
  upload: project_store.Upload,
  held: List(BitArray),
  held_bytes: Int,
  left: Int,
) -> Result(project_store.Upload, Refusal) {
  case read {
    Error(_) -> cut_short(upload)

    // The body is over. It is whole only if everything declared arrived.
    Ok(mist.Done) if left != 0 -> cut_short(upload)
    Ok(mist.Done) -> written(upload, held)
    Ok(mist.Chunk(data:, consume:)) -> {
      let size = bit_array.byte_size(data)
      let held = [data, ..held]
      let held_bytes = held_bytes + size

      // A small read waits in memory for the next, up to one piece.
      case held_bytes >= piece_bytes {
        False ->
          pulled(consume(piece_bytes), upload, held, held_bytes, left - size)
        True -> {
          use upload <- result.try(written(upload, held))
          pulled(consume(piece_bytes), upload, [], 0, left - size)
        }
      }
    }
  }
}

/// Appends the gathered reads, newest first in the list, to the upload.
fn written(
  upload: project_store.Upload,
  held: List(BitArray),
) -> Result(project_store.Upload, Refusal) {
  project_store.add(upload, bit_array.concat(list.reverse(held))) |> refused
}

fn cut_short(
  upload: project_store.Upload,
) -> Result(project_store.Upload, Refusal) {
  project_store.abandon(upload)
  Error(Refusal("bad_request", "the upload ended before its declared length"))
}

/// The length the request declares. A body in chunks of unknown total is refused,
/// because its size could be judged only after storing it.
fn declared_length(request: Request(mist.Connection)) -> Result(Int, Refusal) {
  let refusal =
    Refusal("bad_request", "an upload must declare its content-length")

  // A chunked body has no length to judge, whatever else its headers say.
  use Nil <- result.try(case request.get_header(request, "transfer-encoding") {
    Ok(_) -> Error(refusal)
    Error(Nil) -> Ok(Nil)
  })

  use length <- result.try(
    request.get_header(request, "content-length")
    |> result.try(int.parse)
    |> result.replace_error(refusal),
  )
  use <- bool.guard(when: length < 0, return: Error(refusal))
  Ok(length)
}

/// One field of the request's query, decoded.
fn query(
  request: Request(mist.Connection),
  key: String,
) -> Result(String, Refusal) {
  request.get_query(request)
  |> result.try(list.key_find(_, key))
  |> result.map_error(fn(_) {
    Refusal("bad_request", "`" <> key <> "` is missing")
  })
}

/// A save's answer over HTTP: the body, or the refusal's code and words.
fn answered(
  outcome: Result(JsonValue, Refusal),
) -> Response(mist.ResponseData) {
  // A refusal carries its code twice: as the status, and in words a client reads.
  let #(status, body) = case outcome {
    Ok(body) -> #(200, body)
    Error(refusal) -> #(
      status_of(refusal.code),
      json.Object([
        #("error", json.String(refusal.code)),
        #("message", json.String(refusal.words)),
      ]),
    )
  }

  response.new(status)
  |> response.set_body(mist.Bytes(bytes_tree.from_string(json.to_string(body))))
  |> response.set_header("content-type", "application/json")
  |> response.set_header("x-content-type-options", "nosniff")
}

/// The HTTP status of a control code.
fn status_of(code: String) -> Int {
  case code {
    "not_found" -> 404
    "bad_request" -> 400
    "conflict" -> 409
    _ -> 503
  }
}

// --- checks ------------------------------------------------------------------

/// Whether the project exists.
fn known(
  shelf: Shelf,
  project: String,
) -> Result(catalogue.ProjectState, Refusal) {
  // The id becomes a directory's name, so one the catalogue doesn't hold must
  // never go further than this.
  shelf.project(project)
  |> result.map_error(fn(code) { Refusal(code, "no such project") })
}

/// Whether the project's files may be changed. An archived project is put away as
/// it is, and restoring it is one command.
fn writable(shelf: Shelf, project: String) -> Result(Nil, Refusal) {
  use state <- result.try(known(shelf, project))

  // Only an active project changes.
  case state {
    catalogue.ProjectActive -> Ok(Nil)
    catalogue.ProjectArchived ->
      Error(Refusal(
        "conflict",
        "the project is archived; restore it to change its files",
      ))
  }
}

/// The store's refusals with the control protocol's codes.
fn refused(outcome: Result(a, project_store.Refusal)) -> Result(a, Refusal) {
  use refusal <- result.map_error(outcome)

  // Each kind of refusal has one code.
  case refusal {
    project_store.NotFound -> Refusal("not_found", "no such file")
    project_store.Refused(words:) -> Refusal("bad_request", words)
    project_store.Failed(words:) -> Refusal("unavailable", words)
  }
}

// --- bodies ------------------------------------------------------------------

fn named(project: String, name: String) -> JsonValue {
  json.Object([
    #("project", json.String(project)),
    #("name", json.String(name)),
  ])
}

/// A file of the list.
fn entry_json(entry: project_files.Entry) -> JsonValue {
  // The wire says a pin as a boolean.
  let pin = case entry.pin {
    project_files.Pinned -> json.Bool(True)
    project_files.Unpinned -> json.Bool(False)
  }

  json.Object([
    #("name", json.String(entry.version.name)),
    #("pinned", pin),
    ..version_fields(entry.version)
  ])
}

/// A version of a file's history, whose `ended_ms` is null while the name stands
/// for it.
fn version_json(version: project_files.Version) -> JsonValue {
  // The current version has not ended.
  let ended = case version.standing {
    project_files.Current -> json.Null
    project_files.Ended(at_ms:) -> json.Int(at_ms)
  }

  json.Object([#("ended_ms", ended), ..version_fields(version)])
}

/// What both have in common.
fn version_fields(
  version: project_files.Version,
) -> List(#(String, JsonValue)) {
  [
    #("version", json.Int(version.id)),
    #("digest", json.String(version.digest)),
    #("size", json.Int(version.size)),
    #("saved_ms", json.Int(version.saved_ms)),
    #("saved_by", author_json(version.author)),
  ]
}

/// Who saved a version: the part, and the session and ticket when it has them.
fn author_json(author: project_files.Author) -> JsonValue {
  // The owner has no session to name, and only a worker has a ticket.
  let #(part, session, ticket) = case author {
    project_files.Owner -> #("owner", None, None)
    project_files.Router(session:) -> #("router", Some(session), None)
    project_files.Worker(session:, ticket:) -> #(
      "worker",
      Some(session),
      Some(ticket),
    )
    project_files.Member(session:) -> #("member", Some(session), None)
  }

  json.Object([
    #("part", json.String(part)),
    #("session", or_null(session)),
    #("ticket", or_null(ticket)),
  ])
}

fn or_null(value: Option(String)) -> JsonValue {
  case value {
    Some(text) -> json.String(text)
    None -> json.Null
  }
}

/// What a save did: the version the name stands for now and one word.
fn saved_fields(saved: project_files.Saved) -> List(#(String, JsonValue)) {
  // The previous version stays out, because the history shows it.
  let #(version, word) = case saved {
    project_files.Added(id:) -> #(id, "added")
    project_files.Replaced(id:, ..) -> #(id, "replaced")
    project_files.Unchanged(id:) -> #(id, "unchanged")
  }

  [#("version", json.Int(version)), #("outcome", json.String(word))]
}

/// What the files take up, beside what they may.
fn usage_json(store: Store, usage: project_files.Usage) -> JsonValue {
  json.Object([
    #("stored", json.Int(usage.stored)),
    #("current", json.Int(usage.current)),
    #("files", json.Int(usage.files)),
    #("versions", json.Int(usage.versions)),
    #("limit", json.Int(store.limits.project_bytes)),
    #("file_limit", json.Int(store.limits.file_bytes)),
  ])
}
