//// Catalogues, sessions, readers and copies for the insights tests.
////
//// Every test that opens a catalogue file names a scratch directory of its own
//// through `support/fixtures.scratch`, and the catalogues here hold only
//// synthetic sessions and principals.

import core/clock
import core/ids
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import storage/access
import storage/catalogue.{type Catalogue}
import storage/insights
import support/fixtures

/// A registered session id for a seed, and the registration that made it.
pub fn registration(seed: Int) -> catalogue.Registration {
  let generator = ids.generator(clock.fixed(at: 1_700_000_000_000), seed:)
  let #(id, _) = ids.mint_session(generator)
  let id = ids.session_id_to_string(id)
  catalogue.Registration(
    id:,
    path: "/unopened-loom-insights-test/" <> id <> ".db",
    workspace: "/workspace/insights",
    name: "insights fixture",
    configuration: "/configuration/loom.toml",
    created_at: 1_700_000_000_000,
    request_key: "insights-request-" <> int.to_string(seed),
    state: catalogue.Reserved,
    profile: None,
    model: None,
    executor: "",
    pool: "",
    subtitle: None,
  )
}

/// A path for one test's catalogue, in a scratch directory it owns.
pub fn path(name: String) -> String {
  fixtures.scratch("insights-" <> name) <> "/catalogue.db"
}

/// A catalogue file at `path`, opened, with `sessions` registered from seeds
/// `base`, `base + 1`, and so on.
pub fn open_with_sessions(
  path: String,
  sessions: Int,
  base: Int,
) -> #(Catalogue, List(catalogue.Registration)) {
  let assert Ok(store) = catalogue.open(path) as "the catalogue opens"
  let records = sessions_from(store, sessions, base, [])
  #(store, records)
}

fn sessions_from(
  store: Catalogue,
  remaining: Int,
  seed: Int,
  made: List(catalogue.Registration),
) -> List(catalogue.Registration) {
  case remaining {
    0 -> list.reverse(made)
    _ -> {
      let record = registration(seed)
      let assert Ok(_) = catalogue.reserve(store, record)
        as "a fixture session registers"
      sessions_from(store, remaining - 1, seed + 1, [record, ..made])
    }
  }
}

/// A principal that exists in the catalogue, by id.
pub fn principal(store: Catalogue, id: String) -> access.Principal {
  let assert Ok(digest) =
    access.credential_digest(string.repeat(hex_digit(id), 64))
    as "a fixture digest is valid"
  let assert Ok(found) = access.create_member(store, id, id, digest)
    as "a fixture reader is created"
  found
}

// One hex digit derived from the id's first byte, so two readers get two
// different digests.
fn hex_digit(id: String) -> String {
  case string.first(id) {
    Ok("a") -> "a"
    Ok("b") -> "b"
    Ok("c") -> "c"
    _ -> "d"
  }
}

/// The owner, who holds every session.
pub fn owner(store: Catalogue) -> access.Principal {
  let assert Ok(digest) = access.credential_digest(string.repeat("e", 64))
    as "the owner digest is valid"
  let assert Ok(found) = access.bootstrap_owner(store, "owner", "Owner", digest)
    as "the owner is created"
  found
}

/// One reader of one session, which is what the insights reads take as two
/// labelled ids. Tests build it with `held`, which first grants a member the
/// session as a caller's access check would, so each test reads like the
/// daemon's: ask about access, then read.
pub type Who {
  Who(session_id: String, reader_id: String)
}

/// A reader and a session the reader holds.
pub fn held(
  store: Catalogue,
  reader: access.Principal,
  session_id: String,
) -> Who {
  // A member holds only the sessions it was granted; the owner needs none.
  let _granted = access.grant(store, reader.id, session_id, access.Observer)
  let assert Ok(_authority) = access.authorization(store, reader.id, session_id)
    as "the reader holds the session"
  Who(session_id:, reader_id: reader.id)
}

/// The owner, who holds every session, for tests that do not care about roles.
pub fn held_by_owner(store: Catalogue, session_id: String) -> Who {
  held(store, owner(store), session_id)
}

/// `insights.read_view` for a reader of a session.
pub fn view(store: Catalogue, who: Who) {
  insights.read_view(store, who.session_id, reader_id: who.reader_id)
}

/// `insights.marks` for a reader of a session.
pub fn marks(store: Catalogue, who: Who) {
  insights.marks(store, who.session_id, reader_id: who.reader_id)
}

/// `insights.heads` for one reader over several sessions, which must share
/// that reader.
pub fn heads(store: Catalogue, whos: List(Who)) {
  let reader_id = case whos {
    [first, ..] -> first.reader_id
    [] -> "owner"
  }
  insights.heads(store, list.map(whos, fn(who) { who.session_id }), reader_id:)
}

/// The nonce of the copy a session has now, which is what a reader who just
/// read the view holds. A session with no copy has none, so a valid nonce that
/// no row has stands in.
pub fn nonce_of(store: Catalogue, who: Who) -> String {
  case view(store, who) {
    Ok(Some(read)) -> read.row.nonce
    Ok(None) | Error(_) -> no_nonce
  }
}

/// A well-formed nonce that no copy has.
pub const no_nonce = "00000000000000000000000000000000"

/// `insights.mark` for a reader of a session whose view is the copy's now.
pub fn mark(
  store: Catalogue,
  who: Who,
  generation generation: Int,
  lineage lineage: Int,
  change change: insights.MarkChange,
  marked_at marked_at: Int,
) -> insights.MarkResult {
  mark_of_view(
    store,
    who,
    generation:,
    lineage:,
    nonce: nonce_of(store, who),
    change:,
    marked_at:,
  )
}

/// `insights.mark` for a reader whose view carries the nonce given.
pub fn mark_of_view(
  store: Catalogue,
  who: Who,
  generation generation: Int,
  lineage lineage: Int,
  nonce nonce: String,
  change change: insights.MarkChange,
  marked_at marked_at: Int,
) -> insights.MarkResult {
  insights.mark(
    store,
    session_id: who.session_id,
    reader_id: who.reader_id,
    generation:,
    lineage:,
    nonce:,
    change:,
    marked_at:,
  )
}

/// A press by a reader of a session whose view is the copy's now, with `at`
/// and the press time fixed.
pub fn press_of(
  store: Catalogue,
  who: Who,
  generation: Int,
  lineage: Int,
  seq: Int,
  brief: Int,
) -> insights.Press {
  insights.Press(
    session_id: who.session_id,
    reader_id: who.reader_id,
    generation:,
    lineage:,
    nonce: nonce_of(store, who),
    seq:,
    brief:,
    // The honest time of the record at `seq`: the same convention `copy` uses
    // for the record it covers, so a press below the covered point gives an
    // earlier time than the copy's.
    at: 1000 + seq,
    pressed_at: 9000,
  )
}

/// A copy with a brief covering `seq` at brief number `brief`, at the point
/// `(generation, lineage)`. Its view and cards are short synthetic text.
pub fn copy(
  generation: Int,
  lineage: Int,
  seq: Int,
  brief: Int,
) -> insights.Copy {
  insights.Copy(
    generation:,
    lineage:,
    status: insights.Current,
    covers: Some(insights.Covers(
      entry: "entry-" <> int.to_string(seq),
      seq:,
      at: 1000 + seq,
      brief:,
    )),
    newer_records: 0,
    records_at: 2000,
    model: Some("synthetic/model"),
    written_at: 3000,
    cards: "[[\"l\"," <> int.to_string(seq) <> ",1,0]]",
    view: "{\"v\":1,\"brief\":" <> int.to_string(brief) <> "}",
  )
}

/// A copy with no brief.
pub fn copy_without_brief(generation: Int, lineage: Int) -> insights.Copy {
  insights.Copy(
    ..copy(generation, lineage, 0, 1),
    status: insights.NotRead,
    covers: None,
  )
}
